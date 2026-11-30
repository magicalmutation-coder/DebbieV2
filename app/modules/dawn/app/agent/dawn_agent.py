#!/usr/bin/env python3
"""
dawn_agent.py — Remote pentest callback agent for Dawn

This agent runs inside a remote network and calls back outbound to a Dawn scanner
server (Flask behind a Node HTTP proxy) at a base URL such as:

    https://<your-dawn-tailnet-host>/dawnui

It long-polls Dawn for Nmap jobs, executes allowlisted Nmap commands locally,
parses XML findings, and posts results back using a scoped agent token. The
one-time pairing code or Debbie external API key is used only to bootstrap that token.

Usage examples:

    python dawn_agent.py --base-url https://<your-dawn-tailnet-host>/dawnui --pairing-code CODE
    DAWN_URL=https://<your-dawn-tailnet-host>/dawnui DAWN_PAIRING_CODE=CODE python dawn_agent.py

Authorization note:
Only use this agent to scan networks and systems you are explicitly authorized to
test. Unauthorized scanning may be illegal and unethical.
"""

import argparse
import ipaddress
import json
import os
import sys
import time
import socket
import platform
import subprocess
import urllib.request
import urllib.error
import xml.etree.ElementTree as ET

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------

def log(level, msg, err=False):
    ts = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime())
    line = "[%s] %s %s" % (ts, level.upper(), msg)
    if err:
        print(line, file=sys.stderr)
    else:
        print(line)


# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

def build_url(base_url, path):
    if base_url.endswith("/"):
        base = base_url[:-1]
    else:
        base = base_url
    if not path.startswith("/"):
        path = "/" + path
    return base + path


def http_request(method, url, api_key=None, agent_token=None, pairing_code=None, data=None, timeout=30):
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json",
    }
    if agent_token:
        headers["x-agent-token"] = agent_token
    elif pairing_code:
        headers["x-agent-pairing"] = pairing_code
    elif api_key:
        headers["x-api-key"] = api_key
    else:
        raise ValueError("API key or agent token is required")
    if data is not None:
        body = json.dumps(data).encode("utf-8")
    else:
        body = None
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.getcode()
            content = resp.read()
            if content:
                try:
                    return status, json.loads(content.decode("utf-8"))
                except Exception:
                    return status, None
            else:
                return status, None
    except urllib.error.HTTPError as e:
        try:
            content = e.read()
            if content:
                payload = json.loads(content.decode("utf-8"))
            else:
                payload = None
        except Exception:
            payload = None
        return e.code, payload
    except urllib.error.URLError as e:
        raise e


# ---------------------------------------------------------------------------
# Agent registration and heartbeat
# ---------------------------------------------------------------------------

AGENT_CREDENTIALS_FILE = os.path.expanduser("~/.dawn_agent_credentials.json")


def load_agent_credentials():
    try:
        with open(AGENT_CREDENTIALS_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                return data.get("agent_id"), data.get("agent_token")
    except Exception:
        pass
    return None, None


def save_agent_credentials(agent_id, agent_token):
    try:
        with open(AGENT_CREDENTIALS_FILE, "w", encoding="utf-8") as f:
            json.dump({"agent_id": agent_id, "agent_token": agent_token}, f)
        if os.name == "nt":
            username = os.environ.get("USERNAME", "").strip()
            domain = os.environ.get("USERDOMAIN", "").strip()
            account = (domain + "\\" + username).strip("\\")
            if not account:
                raise RuntimeError("Windows account name is unavailable for credential ACL")
            subprocess.run(
                ["icacls", AGENT_CREDENTIALS_FILE, "/inheritance:r", "/grant:r",
                 account + ":(F)", "NT AUTHORITY\\SYSTEM:(F)"],
                check=True, capture_output=True, text=True, timeout=15
            )
        else:
            os.chmod(AGENT_CREDENTIALS_FILE, 0o600)
    except Exception as e:
        log("warn", "Failed to save agent credentials: %s" % e, err=True)


class AgentAuthError(RuntimeError):
    """A stored scoped token was rejected and no bootstrap credential can rotate it."""


def register_agent(base_url, api_key, agent_token, agent_id, name, verbose=False, pairing_code=None):
    hostname = socket.gethostname()
    os_name = platform.platform()
    version = "1.0.0"
    payload = {
        "agent_id": agent_id if agent_id else None,
        "name": name,
        "hostname": hostname,
        "os": os_name,
        "version": version,
        "remote_addr": "",
    }
    url = build_url(base_url, "/api/agent/register")
    if verbose:
        log("debug", "Registering agent at %s with payload %s" % (url, payload))
    status, resp = http_request("POST", url, api_key=api_key, pairing_code=pairing_code,
                                agent_token=agent_token, data=payload, timeout=30)
    if status == 401:
        bootstrap_available = bool(api_key or pairing_code)
        if agent_token and not bootstrap_available:
            raise AgentAuthError(
                "Saved agent credential was rejected. Generate a new pairing code or provide the bootstrap key."
            )
        if not bootstrap_available:
            raise AgentAuthError("Bootstrap credential was rejected or is not configured.")
        if agent_token:
            if verbose:
                log("warn", "Saved agent token rejected; retrying once with bootstrap authentication")
            payload["rotate_token"] = True
            status, resp = http_request(url=url, method="POST", api_key=api_key,
                                        pairing_code=pairing_code, agent_token=None,
                                        data=payload, timeout=30)
            if status == 401:
                raise AgentAuthError("Bootstrap credential was rejected while recovering the saved agent.")
        else:
            raise AgentAuthError("Bootstrap credential was rejected; generate a fresh pairing code or verify the key and Dawn URL.")
    if status != 200 or not isinstance(resp, dict):
        raise RuntimeError("Agent registration failed with status %s, response %r" % (status, resp))
    new_agent_id = resp.get("agent_id")
    new_agent_token = resp.get("agent_token") or agent_token
    poll_interval = resp.get("poll_interval", 3)
    if not new_agent_id:
        raise RuntimeError("Agent registration response missing agent_id")
    if verbose:
        log("info", "Registered agent_id=%s poll_interval=%s" % (new_agent_id, poll_interval))
    if not new_agent_token:
        raise RuntimeError("Agent registration response missing scoped agent token")
    return new_agent_id, poll_interval, new_agent_token


# ---------------------------------------------------------------------------
# Job polling
# ---------------------------------------------------------------------------

def poll_job(base_url, agent_token, agent_id, wait, verbose=False):
    path = "/api/agent/%s/jobs?wait=%d" % (agent_id, int(wait))
    url = build_url(base_url, path)
    if verbose:
        log("debug", "Polling jobs from %s" % url)
    status, resp = http_request("GET", url, agent_token=agent_token,
                                data=None, timeout=wait + 5)
    if status == 204:
        if verbose:
            log("debug", "No job available (204)")
        return None
    if status != 200:
        raise RuntimeError("Job poll failed with status %s, response %r" % (status, resp))
    if not isinstance(resp, dict):
        return None
    job = resp.get("job")
    if job is None:
        if verbose:
            log("debug", "No job in response")
        return None
    return job


# ---------------------------------------------------------------------------
# Nmap safety and execution
# ---------------------------------------------------------------------------

ALLOWED_FLAGS = {
    "-sn",
    "-Pn",
    "-T4",
    "-sV",
    "-sC",
    "-sT",
    "-sU",
    "-A",
    "-oX",
    "-p",
    "--max-retries",
    "--host-timeout",
    "--script-timeout",
    "--script",
    "--top-ports",
    "-F",
    "-O",
    "--version-light",
    "--version-all",
}
ALLOWED_SCRIPT_CATEGORIES = {"default", "safe", "version", "auth", "vuln"}

SHELL_METACHARS = set(";|&`$><")
MAX_TARGETS = 4094


def is_safe_target(target):
    if not isinstance(target, str) or not target:
        return False
    if target.startswith("-"):
        return False
    for ch in target:
        if ch in SHELL_METACHARS or ch.isspace():
            return False
    return True


def normalize_target(target):
    """Validate Nmap targets, pin hostnames, and bound target counts."""
    if not is_safe_target(target):
        return None

    normalized = []
    target_count = 0
    for token in target.split(","):
        token = token.strip()
        if not token or not is_safe_target(token):
            return None
        try:
            network = ipaddress.ip_network(token, strict=False)
        except ValueError:
            try:
                answers = socket.getaddrinfo(token, None, type=socket.SOCK_STREAM)
                addresses = sorted({
                    ipaddress.ip_address(answer[4][0].split("%", 1)[0])
                    for answer in answers
                    if ":" not in answer[4][0]
                }, key=lambda address: int(address))
            except (OSError, ValueError):
                return None
            if not addresses:
                return None
            target_count += len(addresses)
            normalized.extend(str(address) for address in addresses)
        else:
            if network.version != 4:
                return None
            address_count = network.num_addresses
            if network.version == 4 and 1 <= network.prefixlen <= 30:
                address_count -= 2
            target_count += address_count
            normalized.append(str(network.network_address) if network.prefixlen == network.max_prefixlen else str(network))
        if target_count > MAX_TARGETS:
            return None

    return ",".join(dict.fromkeys(normalized)) or None


def is_value_for_flag(value):
    # Accept numbers, port lists, timeouts like "20s", script names like "vuln", "-" for stdout
    if value == "-":
        return True
    if value.isdigit():
        return True
    if "," in value:
        # port list or similar
        parts = value.split(",")
        if all(p.strip().isdigit() for p in parts if p.strip()):
            return True
    # simple heuristic: alnum plus some punctuation
    for ch in value:
        if not (ch.isalnum() or ch in "._-:/"):
            return False
    return True


def is_allowed_script_selection(value):
    categories = [part.strip().lower() for part in str(value).split(",") if part.strip()]
    return bool(categories) and all(category in ALLOWED_SCRIPT_CATEGORIES for category in categories)


def validate_nmap_args(args):
    """
    Validate Nmap arguments against allowlist.
    args: list of strings (options.options from job)
    Returns (ok, error_message) where ok is bool.
    """
    if not isinstance(args, list) or not args or any(not isinstance(a, str) for a in args):
        return False, "no arguments provided"
    # Require XML output to stdout; Dawn appends some safe script flags after it.
    if not any(args[i:i + 2] == ["-oX", "-"] for i in range(len(args) - 1)):
        return False, "missing -oX - for XML output"
    i = 0
    while i < len(args):
        arg = args[i]
        if isinstance(arg, str) and arg.startswith("--script="):
            if not is_allowed_script_selection(arg.split("=", 1)[1]):
                return False, "arg not allowed: %s" % arg
            i += 1
            continue
        if arg.startswith("-"):
            if arg not in ALLOWED_FLAGS:
                return False, "arg not allowed: %s" % arg
            # Flags that expect a value: handle next token
            if arg in ("-oX", "-p", "--max-retries", "--host-timeout", "--script-timeout",
                       "--script", "--top-ports", "-O"):
                if i + 1 >= len(args):
                    return False, "missing value for flag %s" % arg
                val = args[i + 1]
                if val.startswith("-") and not (arg == "-oX" and val == "-"):
                    return False, "arg not allowed as value for %s: %s" % (arg, val)
                if arg == "--script" and not is_allowed_script_selection(val):
                    return False, "arg not allowed as value for %s: %s" % (arg, val)
                if not is_value_for_flag(val):
                    return False, "arg not allowed: %s" % val
                i += 2
                continue
            else:
                i += 1
                continue
        else:
            # Value not preceded by flag: must be allowed as standalone (rare)
            if not is_value_for_flag(arg):
                return False, "arg not allowed: %s" % arg
            i += 1
    return True, ""


def shell_quote(arg):
    """
    Minimal shell-safe quoting for building a human-readable command string.
    Does NOT affect subprocess invocation (which uses list args, shell=False).
    """
    if not arg:
        return "''"
    safe = True
    for ch in arg:
        if not (ch.isalnum() or ch in "._-/:"):
            safe = False
            break
    if safe:
        return arg
    # Simple single-quote escaping
    return "'" + arg.replace("'", "'\"'\"'") + "'"


def parse_nmap_xml(xml_text, verbose=False):
    findings = []
    if not xml_text:
        return findings
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as e:
        if verbose:
            log("warn", "XML parse error: %s" % e, err=True)
        return findings
    # Iterate hosts
    for host in root.findall("host"):
        host_finding_start = len(findings)
        # host address
        addr = ""
        addr_elem = host.find("address")
        if addr_elem is not None:
            addr = addr_elem.get("addr", "") or ""
        if not addr:
            # fallback to hostname
            hn = host.find("hostnames/hostname")
            if hn is not None:
                addr = hn.get("name", "") or ""
        if not addr:
            addr = ""
        # host state
        status_elem = host.find("status")
        host_state = "up"
        if status_elem is not None:
            host_state = status_elem.get("state", "up") or "up"
        # ports
        for port in host.findall(".//port"):
            portid = port.get("portid")
            protocol = port.get("protocol", "") or ""
            state_elem = port.find("state")
            state = ""
            if state_elem is not None:
                state = state_elem.get("state", "") or ""
            service_elem = port.find("service")
            service_name = ""
            product = ""
            version = ""
            if service_elem is not None:
                service_name = service_elem.get("name", "") or ""
                product = service_elem.get("product", "") or ""
                version = service_elem.get("version", "") or ""
            try:
                port_int = int(portid) if portid is not None else 0
            except ValueError:
                port_int = 0
            findings.append({
                "host": addr,
                "host_state": host_state,
                "port": port_int,
                "protocol": protocol,
                "state": state,
                "service": service_name,
                "product": product,
                "version": version,
            })
        if len(findings) == host_finding_start and addr:
            findings.append({
                "host": addr,
                "host_state": host_state,
                "port": 0,
                "protocol": "",
                "state": "host_discovery",
                "service": "host discovery",
                "product": "",
                "version": "",
            })
    return findings


def execute_nmap_job(job, job_timeout_default, verbose=False):
    """
    Execute a single Nmap job.
    Returns a dict suitable for POST /api/agent/<agent_id>/jobs/<job_id>.
    """
    job_id = job.get("job_id")
    scan_id = job.get("scan_id")
    target = job.get("target")
    options = job.get("options") or {}
    mode = options.get("mode", "")
    args = options.get("options") or []

    started_at = time.time()
    finished_at = started_at
    progress = []

    if verbose:
        log("info", "Executing job_id=%s scan_id=%s target=%s mode=%s args=%s" %
            (job_id, scan_id, target, mode, args))

    # Validate the target and profile without applying a CIDR allowlist.
    validated_target = normalize_target(target)
    if not validated_target:
        finished_at = time.time()
        progress.append("rejected: invalid target or target count exceeds the local cap")
        return {
            "status": "failed",
            "command": "",
            "exit_code": -1,
            "findings": [],
            "raw_output": "",
            "stderr": "invalid target or target count exceeds the local cap",
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
            "error": "invalid target or target count exceeds the local cap",
        }

    ok, err_msg = validate_nmap_args(args)
    if not ok:
        finished_at = time.time()
        progress.append("rejected: %s" % err_msg)
        return {
            "status": "failed",
            "command": "",
            "exit_code": -1,
            "findings": [],
            "raw_output": "",
            "stderr": err_msg,
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
            "error": err_msg,
        }

    # Build command list
    cmd = ["nmap"] + list(args) + [validated_target]
    command_str = "nmap " + " ".join(shell_quote(a) for a in (list(args) + [validated_target]))
    progress.append("starting nmap")

    # Determine timeout
    if mode == "passive":
        mode_timeout = 300
    else:
        mode_timeout = 900
    timeout = min(job_timeout_default, mode_timeout)

    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            shell=False,
        )
        finished_at = time.time()
        progress.append("nmap finished")
        exit_code = result.returncode
        stdout = result.stdout or ""
        stderr = result.stderr or ""
        status = "completed" if exit_code == 0 else "failed"

        findings = []
        if exit_code == 0:
            findings = parse_nmap_xml(stdout, verbose=verbose)
        else:
            findings = []

        if not findings and exit_code == 0:
            progress.append("xml parse failed or no ports")

        return {
            "status": status,
            "command": command_str,
            "exit_code": exit_code,
            "findings": findings,
            "raw_output": stdout,
            "stderr": stderr,
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
        }

    except subprocess.TimeoutExpired as e:
        finished_at = time.time()
        progress.append("timeout")
        stdout = e.stdout or ""
        stderr = "nmap timeout after %s seconds" % timeout
        return {
            "status": "timeout",
            "command": command_str,
            "exit_code": -1,
            "findings": [],
            "raw_output": stdout or "",
            "stderr": stderr,
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
            "error": "timeout",
        }
    except FileNotFoundError:
        finished_at = time.time()
        progress.append("nmap not found")
        stderr = "nmap not found on system"
        return {
            "status": "failed",
            "command": command_str,
            "exit_code": -1,
            "findings": [],
            "raw_output": "",
            "stderr": stderr,
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
            "error": "nmap not found",
        }
    except Exception as e:
        finished_at = time.time()
        progress.append("error: %s" % e)
        stderr = "unexpected error: %s" % e
        return {
            "status": "failed",
            "command": command_str,
            "exit_code": -1,
            "findings": [],
            "raw_output": "",
            "stderr": stderr,
            "started_at": started_at,
            "finished_at": finished_at,
            "progress": progress,
            "error": str(e),
        }


# ---------------------------------------------------------------------------
# Result posting
# ---------------------------------------------------------------------------

def post_job_result(base_url, agent_token, agent_id, job_id, result_payload, verbose=False):
    path = "/api/agent/%s/jobs/%s" % (agent_id, job_id)
    url = build_url(base_url, path)
    attempts = 0
    max_attempts = 3
    while attempts < max_attempts:
        attempts += 1
        if verbose:
            log("debug", "Posting job result attempt %d to %s" % (attempts, url))
        try:
            status, resp = http_request("POST", url, agent_token=agent_token,
                                        data=result_payload, timeout=60)
        except urllib.error.URLError as e:
            log("error", "Network error posting job result: %s" % e, err=True)
            if attempts < max_attempts:
                time.sleep(5)
                continue
            else:
                return False
        if status != 200:
            log("error", "Job result post failed (status %s, resp %r)" % (status, resp), err=True)
            if attempts < max_attempts:
                time.sleep(5)
                continue
            else:
                return False
        if isinstance(resp, dict) and resp.get("ok"):
            if verbose:
                log("info", "Job result accepted by server")
            return True
        else:
            log("error", "Job result post response not ok: %r" % resp, err=True)
            if attempts < max_attempts:
                time.sleep(5)
                continue
            else:
                return False
    return False


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description="Dawn remote pentest callback agent")
    parser.add_argument("--base-url", help="Base URL for Dawn (e.g. http://host:3000/dawnui)")
    parser.add_argument("--key", help="One-time bootstrap API key; not retained after enrollment")
    parser.add_argument("--pairing-code", help="One-time code generated from Dawn's authenticated Agents page")
    parser.add_argument("--agent-token", help="Existing scoped token (normally loaded from local credentials)")
    parser.add_argument("--name", help="Agent name (default: hostname)")
    parser.add_argument("--agent-id", help="Existing agent_id to reuse")
    parser.add_argument("--interval", type=int, default=3, help="Heartbeat/short-poll interval seconds")
    parser.add_argument("--wait", type=int, default=20, help="Long-poll wait seconds")
    parser.add_argument("--job-timeout", type=int, default=900, help="Maximum per-job timeout seconds")
    parser.add_argument("--once", action="store_true", help="Run a single poll cycle then exit")
    parser.add_argument("--verbose", action="store_true", help="Enable verbose logging")
    args = parser.parse_args()

    base_url = args.base_url or os.environ.get("DAWN_URL")
    api_key = args.key or os.environ.get("DAWN_API_KEY") or os.environ.get("DEBBIEBOT_API_KEY")
    pairing_code = args.pairing_code or os.environ.get("DAWN_PAIRING_CODE")
    saved_agent_id, saved_agent_token = load_agent_credentials()
    agent_token = args.agent_token or os.environ.get("DAWN_AGENT_TOKEN") or saved_agent_token
    if not base_url:
        log("error", "Base URL is required (use --base-url or DAWN_URL)", err=True)
        sys.exit(1)
    if not api_key and not agent_token and not pairing_code:
        log("error", "Bootstrap API key, one-time pairing code, or scoped agent token is required", err=True)
        sys.exit(1)

    name = args.name or socket.gethostname()
    agent_id = args.agent_id or os.environ.get("DAWN_AGENT_ID") or saved_agent_id
    interval = max(1, int(args.interval))
    wait = max(1, int(args.wait))
    job_timeout_default = max(1, int(args.job_timeout))
    verbose = args.verbose
    once = args.once

    log("info", "Starting Dawn agent (base_url=%s, name=%s)" % (base_url, name))

    backoff = interval
    last_register_time = 0
    poll_interval_from_server = interval

    # Initial registration with backoff
    while True:
        try:
            agent_id, poll_interval_from_server, agent_token = register_agent(
                base_url, api_key, agent_token, agent_id, name,
                verbose=verbose, pairing_code=pairing_code
            )
            save_agent_credentials(agent_id, agent_token)
            api_key = None
            pairing_code = None
            args.key = None
            args.pairing_code = None
            os.environ.pop("DAWN_API_KEY", None)
            os.environ.pop("DEBBIEBOT_API_KEY", None)
            os.environ.pop("DAWN_PAIRING_CODE", None)
            last_register_time = time.time()
            break
        except AgentAuthError as e:
            log("error", str(e), err=True)
            sys.exit(1)
        except Exception as e:
            log("error", "Initial registration failed: %s" % e, err=True)
            log("info", "Retrying registration in %s seconds" % backoff)
            time.sleep(backoff)
            backoff = min(backoff * 2, 60)

    log("info", "Agent ready: agent_id=%s" % agent_id)

    try:
        while True:
            now = time.time()
            # Heartbeat every 60s
            if now - last_register_time >= 60:
                try:
                    if verbose:
                        log("debug", "Sending heartbeat registration")
                    agent_id, poll_interval_from_server, agent_token = register_agent(
                        base_url, api_key, agent_token, agent_id, name,
                        verbose=verbose, pairing_code=pairing_code
                    )
                    save_agent_credentials(agent_id, agent_token)
                    last_register_time = time.time()
                    backoff = interval
                except Exception as e:
                    log("error", "Heartbeat registration failed: %s" % e, err=True)
                    if isinstance(e, AgentAuthError):
                        log("error", "Re-enroll with a bootstrap key to recover this agent", err=True)
                        break
                    log("info", "Will retry heartbeat in %s seconds" % backoff)
                    time.sleep(backoff)
                    backoff = min(backoff * 2, 60)
                    continue

            # Poll for job
            try:
                job = poll_job(base_url, agent_token, agent_id, wait=wait, verbose=verbose)
                backoff = interval
            except Exception as e:
                log("error", "Job poll failed: %s" % e, err=True)
                log("info", "Retrying poll in %s seconds" % backoff)
                time.sleep(backoff)
                backoff = min(backoff * 2, 60)
                if once:
                    break
                continue

            if job is None:
                if verbose:
                    log("debug", "No job received; sleeping %s seconds" % poll_interval_from_server)
                time.sleep(poll_interval_from_server)
                if once:
                    break
                continue

            job_id = job.get("job_id")
            if verbose:
                log("info", "Received job_id=%s" % job_id)

            # Execute job
            result_payload = execute_nmap_job(job, job_timeout_default, verbose=verbose)
            # Post result
            success = post_job_result(base_url, agent_token, agent_id, job_id,
                                      result_payload, verbose=verbose)
            if not success:
                log("error", "Failed to deliver job result for job_id=%s" % job_id, err=True)

            if once:
                break

    except KeyboardInterrupt:
        log("info", "Received Ctrl+C, shutting down agent")
    except Exception as e:
        log("error", "Unexpected error in main loop: %s" % e, err=True)
        log("info", "Agent exiting due to error")
    finally:
        log("info", "Dawn agent stopped")


if __name__ == "__main__":
    main()
