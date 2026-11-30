import subprocess
import uuid
import time
import re
import threading
from typing import Any, Callable, Dict, Optional
from xml.etree import ElementTree as ET

from app.storage import PersistenceWriter
from app.services.net_utils import resolve_target_ip


class ScanError(Exception):
    """Raised when an Nmap scan cannot be executed."""


class NmapRunner:
    def __init__(self, writer: PersistenceWriter, timeout: int = 300):
        self.writer = writer
        self.timeout = timeout

    def _build_command(self, target: str, options: Dict[str, Any]) -> list[str]:
        if target.startswith("-"):
            raise ScanError(f"Refusing target that looks like an option: {target!r}")

        # Bare hostnames (nas) often fail inside the container because
        # Docker does not inherit the host's DNS search suffix. Resolve first.
        scan_target = target
        try:
            if "/" not in target and not any(c in target for c in " ,;"):
                resolved = resolve_target_ip(target)
                if resolved and resolved != target:
                    scan_target = resolved
        except Exception:
            scan_target = target

        raw_opts: list[str] = []
        for opt in (options or {}).get("options", []) or []:
            if opt == "-oX -":
                raw_opts.extend(["-oX", "-"])
            else:
                raw_opts.extend(str(opt).split())

        # Force nmap to finish (with partial results) before subprocess timeout.
        # Without this, -sV/-sC/--script=vuln can hang past 900s on filtered ports.
        joined = " ".join(raw_opts)
        if "-T" not in joined:
            raw_opts = ["-T4", "--max-retries", "1"] + raw_opts
        if "--host-timeout" not in joined:
            # LAN hosts should finish well under 3 minutes with -T4; never let
            # nmap sit until the hard subprocess kill (partial XML is kept).
            host_timeout = max(60, min(int(self.timeout) - 30, 180))
            raw_opts.extend(["--host-timeout", f"{host_timeout}s"])
        if "--script-timeout" not in joined and "--script" in joined:
            raw_opts.extend(["--script-timeout", "20s"])

        return ["nmap", *raw_opts, scan_target]

    # Nmap script ids whose output reliably names the software behind a port,
    # in descending order of trustworthiness.
    _PRODUCT_SCRIPT_IDS = (
        "http-server-header",
        "ssl-cert",
        "ssh-hostkey",
        "smb-os-discovery",
        "smb2-os-discovery",
        "ms-info",
        "banner",
        "service-detection",
    )

    @staticmethod
    def _product_from_scripts(port_elem) -> str:
        """Best-effort product name from a port's NSE script output."""
        for script in port_elem.findall("script"):
            script_id = (script.get("id") or "").lower()
            if script_id not in NmapRunner._PRODUCT_SCRIPT_IDS:
                continue
            text = (script.get("output") or "").strip()
            if not text:
                continue
            first_line = text.splitlines()[0].strip()
            # "Apache" from an http-server-header is exactly what we want. Skip
            # status lines, Nmap's own "<empty>" placeholder, and bare numbers.
            if not first_line or first_line.lower().startswith("http/"):
                continue
            if first_line.startswith("<") and first_line.endswith(">"):
                continue
            candidate = first_line.split()[0].strip(":,;")
            if candidate and any(ch.isalpha() for ch in candidate):
                return candidate
        return ""

    @staticmethod
    def _version_from_scripts(port_elem) -> str:
        """Pull a version-looking token out of a script's first line."""
        for script in port_elem.findall("script"):
            script_id = (script.get("id") or "").lower()
            if script_id not in NmapRunner._PRODUCT_SCRIPT_IDS:
                continue
            text = (script.get("output") or "").strip()
            if not text:
                continue
            match = re.search(r"\b(\d+(?:\.\d+)+)\b", text.splitlines()[0])
            if match:
                return match.group(1)
        return ""

    def _parse_xml_output(self, xml_output: str) -> Dict[str, Any]:
        """Parse nmap XML output and return structured results."""
        findings = []
        try:
            root = ET.fromstring(xml_output)
            for host in root.findall(".//host"):
                addr = host.find("address")
                ip = addr.get("addr", "unknown") if addr is not None else "unknown"

                state_el = host.find("status")
                state = state_el.get("state", "unknown") if state_el is not None else "unknown"

                ports_el = host.find("ports")
                if ports_el is not None:
                    for port in ports_el.findall("port"):
                        port_id = port.get("portid", "?")
                        protocol = port.get("protocol", "?")

                        state_node = port.find("state")
                        port_state = state_node.get("state", "unknown") if state_node is not None else "unknown"

                        service = port.find("service")
                        service_name = service.get("name", "") if service is not None else ""
                        product = service.get("product", "") if service is not None else ""
                        version = service.get("version", "") if service is not None else ""
                        extrainfo = service.get("extrainfo", "") if service is not None else ""
                        tunnel = service.get("tunnel", "") if service is not None else ""

                        # Nmap writes the literal string "<empty>" when it has no product at all,
                        # so a blank product is not the only unusable value.
                        if not (product or "").replace("<empty>", "").strip():
                            # -sV often leaves product empty when the banner is
                            # unusual, but a script may still have identified the
                            # software (http-server-header, ssl-cert, etc). Without
                            # a product, downstream exploit selection has nothing
                            # to match against and falls back to guessing.
                            product = self._product_from_scripts(port)
                            if product:
                                version = version.strip() or self._version_from_scripts(port)
                        # Normalise Nmap's "<empty>" placeholder to a real blank,
                        # so callers see a genuinely unknown product.
                        if not product.strip():
                            product = ""

                        findings.append({
                            "host": ip,
                            "host_state": state,
                            "port": port_id,
                            "protocol": protocol,
                            "state": port_state,
                            "service": service_name,
                            "product": product,
                            "version": version,
                            "extrainfo": extrainfo,
                            "tunnel": tunnel,
                        })
        except ET.ParseError as e:
            findings.append({"parse_error": str(e)})

        return findings

    def run_scan(self, target: str, options: Dict[str, Any], scan_id: str | None = None,
                 progress_callback: Optional[Callable[[str], None]] = None) -> Dict[str, Any]:
        scan_id = scan_id or str(uuid.uuid4())
        command = self._build_command(target, options)

        def log(msg: str):
            print(f"[penpal] {msg}")
            if progress_callback:
                progress_callback(msg)

        log(f"Starting scan {scan_id} on target: {target}")
        log(f"Command: {' '.join(command)}")

        initial_result = {
            "scan_id": scan_id,
            "target": target,
            "mode": options.get("mode", "unknown"),
            "command": command,
            "exit_code": None,
            "findings": [],
            "raw_output": "",
            "stderr": "",
            "status": "running",
            "started_at": time.time(),
        }
        self.writer.write(scan_id, initial_result)

        proc = None
        reader_threads = []
        stdout_chunks = []
        stderr_chunks = []

        def drain(stream, chunks, stream_name: str):
            for raw_line in iter(stream.readline, ""):
                chunks.append(raw_line)
                line = raw_line.rstrip("\r\n")
                if not line:
                    continue
                visible = line[:1000]
                if len(line) > 1000:
                    visible += " … [line clipped]"
                try:
                    log(f"Nmap {stream_name}: {visible}")
                except Exception as callback_error:
                    # A UI/event callback must never stop draining a subprocess pipe.
                    print(f"[penpal] Progress callback failed: {callback_error}")

        try:
            log("Launching nmap process...")
            proc = subprocess.Popen(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
            )
            reader_threads = [
                threading.Thread(target=drain, args=(proc.stdout, stdout_chunks, "stdout"), daemon=True),
                threading.Thread(target=drain, args=(proc.stderr, stderr_chunks, "stderr"), daemon=True),
            ]
            for thread in reader_threads:
                thread.start()

            return_code = proc.wait(timeout=self.timeout)
            for thread in reader_threads:
                thread.join()
            stdout_text = "".join(stdout_chunks)
            stderr_text = "".join(stderr_chunks)
            log(f"Nmap exited with code {return_code}")
        except subprocess.TimeoutExpired:
            if proc is not None:
                try:
                    proc.kill()
                except OSError:
                    pass
                proc.wait()
            for thread in reader_threads:
                thread.join()
            partial = "".join(stdout_chunks)
            stderr_partial = "".join(stderr_chunks)
            log(f"Scan timed out after {self.timeout} seconds")
            findings = self._parse_xml_output(partial) if partial else []
            if partial and not findings:
                findings = [{"parse_error": "timeout with incomplete XML"}]
            result = {
                **initial_result,
                "exit_code": -1,
                "findings": findings,
                "raw_output": partial,
                "stderr": stderr_partial or "Timed out",
                "status": "timeout",
                "finished_at": time.time(),
            }
            self.writer.write(scan_id, result)
            raise ScanError(f"Nmap scan timed out after {self.timeout} seconds.")
        except FileNotFoundError:
            log("ERROR: nmap binary not found")
            result = {**initial_result, "exit_code": -1, "status": "error", "stderr": "nmap not found"}
            self.writer.write(scan_id, result)
            raise ScanError("Nmap command not found. Ensure nmap is installed in the container.")
        except Exception as e:
            if proc is not None:
                if proc.poll() is None:
                    try:
                        proc.kill()
                    except OSError:
                        pass
                    proc.wait()
                for thread in reader_threads:
                    thread.join()
            log(f"ERROR: {e}")
            result = {**initial_result, "exit_code": -1, "status": "error", "stderr": str(e)}
            self.writer.write(scan_id, result)
            raise ScanError(f"Unexpected error during scan: {e}")

        log("Parsing nmap output...")
        findings = self._parse_xml_output(stdout_text)
        log(f"Found {len(findings)} result(s)")

        result = {
            "scan_id": scan_id,
            "target": target,
            "mode": options.get("mode", "unknown"),
            "command": command,
            "exit_code": return_code,
            "findings": findings,
            "raw_output": stdout_text,
            "stderr": stderr_text,
            "status": "completed",
            "started_at": initial_result["started_at"],
            "finished_at": time.time(),
        }

        self.writer.write(scan_id, result)
        log(f"Scan {scan_id} complete (exit={return_code}), persisted.")
        return result
