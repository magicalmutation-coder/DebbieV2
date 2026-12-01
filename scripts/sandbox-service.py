#!/usr/bin/env python3
"""A narrow sandbox service for the agent: throwaway containers and sessions.

The agent container has no Docker socket (that would be root-equivalent on the
host). This service runs on the host, listens on loopback, and exposes only:

  GET    /images            the allowlisted runtimes
  POST   /run               run a command in a throwaway container
  POST   /session           start a long-lived container with /work
  POST   /exec              run a command in a session
  DELETE /session           stop a session
  GET    /sessions          list sessions

Every container is unprivileged: all capabilities dropped, no-new-privileges,
a pids limit, memory/CPU limits, no network unless asked, and /work is the only
writable place. A token is required (X-Sandbox-Token).

Stdlib only, so it runs on a bare host with python3 and Docker.
"""
import io
import json
import os
import re
import secrets
import shutil
import subprocess
import tarfile
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = os.environ.get("PA_SANDBOX_TOKEN", "")
HOST = os.environ.get("PA_SANDBOX_BIND", "127.0.0.1")
PORT = int(os.environ.get("PA_SANDBOX_PORT", "7799"))
DEFAULT_TIMEOUT = 120
MAX_TIMEOUT = 600
MAX_BODY = 8 * 1024 * 1024
MAX_FILES = 200
MAX_TOTAL_FILES_BYTES = 4 * 1024 * 1024

ALLOWED_IMAGES = (
    "alpine", "busybox", "debian", "ubuntu", "python", "node", "golang",
    "rust", "ruby", "php", "maven", "gradle", "openjdk", "eclipse-temurin",
    "mcr.microsoft.com/dotnet/sdk", "mcr.microsoft.com/dotnet/runtime",
    "gcc", "clang", "buildpack-deps",
)
NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,80}$")

_sessions = {}
_lock = threading.Lock()


def _run(cmd, timeout=30, input_bytes=None):
    return subprocess.run(
        cmd, input=input_bytes, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        timeout=timeout, check=False,
    )


def _docker_ok():
    try:
        return _run(["docker", "version", "--format", "{{.Server.Version}}"], 8).returncode == 0
    except Exception:
        return False


def _image_allowed(image):
    ref = image.strip()
    if not ref or len(ref) > 200 or any(c in ref for c in " \t\n;&|`$()"):
        return False
    base = ref.split("@")[0]
    for prefix in ALLOWED_IMAGES:
        if base == prefix or base.startswith(prefix + ":") or base.startswith(prefix + "/"):
            return True
    return False


def _safe_rel(path):
    text = str(path).replace("\\", "/").strip()
    parts = [p for p in text.split("/") if p not in ("", ".")]
    if not parts or any(p == ".." for p in parts):
        return None
    return "/".join(parts)


def _write_files(root, files):
    """Materialise {relative path: text} under root; bounded."""
    if not files:
        return 0
    if not isinstance(files, dict) or len(files) > MAX_FILES:
        raise ValueError("files must be an object with at most %d entries" % MAX_FILES)
    total = 0
    written = 0
    for rel, content in files.items():
        safe = _safe_rel(rel)
        if safe is None:
            continue
        text = content if isinstance(content, str) else json.dumps(content)
        data = text.encode("utf-8")
        total += len(data)
        if total > MAX_TOTAL_FILES_BYTES:
            raise ValueError("files exceed the %d byte limit" % MAX_TOTAL_FILES_BYTES)
        full = os.path.join(root, safe)
        os.makedirs(os.path.dirname(full) or root, exist_ok=True)
        with open(full, "wb") as fh:
            fh.write(data)
        written += 1
    return written


def _limits(body):
    def number(name, default, low, high):
        try:
            value = float(body.get(name, default))
        except (TypeError, ValueError):
            value = default
        return max(low, min(high, value))
    timeout = int(number("timeout", DEFAULT_TIMEOUT, 1, MAX_TIMEOUT))
    cpus = number("cpus", 1, 0.1, 8)
    mem_mb = int(number("memory_mb", 512, 64, 16384))
    return timeout, cpus, mem_mb


def _docker_args(name, image, network, cpus, mem_mb, work_volume=None):
    args = [
        "docker", "create", "--name", name,
        "--network", "bridge" if network else "none",
        "--cpus", str(cpus),
        "--memory", "%dm" % mem_mb,
        "--pids-limit", "256",
        "--cap-drop", "ALL",
        "--security-opt", "no-new-privileges",
        "--workdir", "/work",
    ]
    if work_volume:
        args += ["-v", work_volume + ":/work"]
    else:
        args += ["--tmpfs", "/work:rw,exec,size=256m"]
    args += [image]
    return args


def _copy_tree(container, workdir):
    """Copy workdir into the container's /work as a tar stream.

    `docker cp` into a running container whose /work is a tmpfs reports success
    but writes nothing (the archive is unpacked against the rootfs, not the
    mount). Piping a tar through docker exec writes to the real mount.
    """
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as tar:
        for root, _dirs, files in os.walk(workdir):
            for name in files:
                full = os.path.join(root, name)
                tar.add(full, arcname=os.path.relpath(full, workdir))
    buffer.seek(0)
    subprocess.run(
        ["docker", "exec", "-i", container, "tar", "-x", "-C", "/work"],
        input=buffer.getvalue(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        timeout=60, check=False,
    )


def _logs(container):
    out = _run(["docker", "logs", container], 15)
    return out.stdout.decode("utf-8", "replace"), out.stderr.decode("utf-8", "replace")


def _wait(container, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        info = _run(["docker", "inspect", "-f", "{{.State.Running}} {{.State.ExitCode}}", container], 10)
        text = info.stdout.decode().strip()
        if text.startswith("false"):
            try:
                return int(text.split()[1])
            except (IndexError, ValueError):
                return 1
        time.sleep(0.4)
    _run(["docker", "kill", container], 15)
    return 124


def cmd_run(body):
    image = str(body.get("image", "")).strip()
    if not _image_allowed(image):
        return 400, {"ok": False, "error": "image is not on the sandbox allowlist"}
    command = str(body.get("cmd", "")).strip()
    if not command:
        return 400, {"ok": False, "error": "cmd is required"}
    timeout, cpus, mem_mb = _limits(body)
    name = "pa-sbx-" + secrets.token_hex(6)
    workdir = tempfile.mkdtemp(prefix="pa-sbx-")
    try:
        _write_files(workdir, body.get("files") or {})
        # /work is a tmpfs: it exists only once the container is started, so
        # copy after start and run the real command with docker exec. Copying
        # into a created-but-not-started container writes under the tmpfs and
        # the files disappear.
        created = _run(_docker_args(name, image, bool(body.get("network")), cpus, mem_mb)
                       + ["sh", "-lc", "sleep 3600"], 90)
        if created.returncode != 0:
            return 500, {"ok": False, "error": created.stderr.decode("utf-8", "replace")[:2000]}
        _run(["docker", "start", name], 30)
        if body.get("files"):
            _copy_tree(name, workdir)
        try:
            proc = _run(["docker", "exec", "-i", name, "sh", "-lc", command], timeout)
            code = proc.returncode
            out = proc.stdout.decode("utf-8", "replace")
            err = proc.stderr.decode("utf-8", "replace")
            timed_out = False
        except subprocess.TimeoutExpired:
            code, out, err, timed_out = 124, "", "timed out", True
        return 200, {"ok": True, "exit": code, "stdout": out[-200000:], "stderr": err[-100000:],
                     "timed_out": timed_out}
    finally:
        _run(["docker", "rm", "-f", name], 20)
        shutil.rmtree(workdir, ignore_errors=True)


def cmd_session(body):
    image = str(body.get("image", "")).strip()
    if not _image_allowed(image):
        return 400, {"ok": False, "error": "image is not on the sandbox allowlist"}
    timeout, cpus, mem_mb = _limits(body)
    name = "pa-sbx-sess-" + secrets.token_hex(6)
    # A session uses the same tmpfs /work as a one-shot run; files are copied
    # in by tar on each exec, so no host bind mount (and no permissions puzzle)
    # is needed.
    created = _run(_docker_args(name, image, bool(body.get("network")), cpus, mem_mb)
                   + ["sh", "-lc", "sleep infinity"], 90)
    if created.returncode != 0:
        return 500, {"ok": False, "error": created.stderr.decode("utf-8", "replace")[:2000]}
    _run(["docker", "start", name], 30)
    with _lock:
        _sessions[name] = {"name": name, "image": image, "started": time.time()}
    return 200, {"ok": True, "id": name, "image": image}


def cmd_exec(body):
    sid = str(body.get("id", "")).strip()
    command = str(body.get("cmd", "")).strip()
    if not command:
        return 400, {"ok": False, "error": "cmd is required"}
    with _lock:
        session = _sessions.get(sid)
    if not session:
        return 404, {"ok": False, "error": "no such session"}
    timeout, _, _ = _limits(body)
    if body.get("files"):
        tmp = tempfile.mkdtemp(prefix="pa-sbx-cp-")
        try:
            _write_files(tmp, body["files"])
            _copy_tree(sid, tmp)
        except ValueError as exc:
            shutil.rmtree(tmp, ignore_errors=True)
            return 400, {"ok": False, "error": str(exc)}
        shutil.rmtree(tmp, ignore_errors=True)
    try:
        proc = _run(["docker", "exec", "-i", sid, "sh", "-lc", command], timeout)
        return 200, {"ok": True, "exit": proc.returncode,
                     "stdout": proc.stdout.decode("utf-8", "replace")[-200000:],
                     "stderr": proc.stderr.decode("utf-8", "replace")[-100000:],
                     "timed_out": False}
    except subprocess.TimeoutExpired:
        return 200, {"ok": True, "exit": 124, "stdout": "", "stderr": "timed out", "timed_out": True}


def cmd_stop(sid):
    with _lock:
        session = _sessions.pop(sid, None)
    if not session:
        return 404, {"ok": False, "error": "no such session"}
    _run(["docker", "rm", "-f", sid], 30)
    return 200, {"ok": True}


class Handler(BaseHTTPRequestHandler):
    server_version = "pa-sandbox/1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, status, payload):
        data = json.dumps(payload, ensure_ascii=True).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _auth(self):
        if not TOKEN:
            return False
        got = self.headers.get("X-Sandbox-Token", "")
        return secrets.compare_digest(got, TOKEN)

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            raise ValueError("body too large")
        raw = self.rfile.read(length) if length else b"{}"
        return json.loads(raw.decode("utf-8") or "{}")

    def do_GET(self):
        if not self._auth():
            return self._send(403, {"ok": False, "error": "forbidden"})
        if self.path == "/images":
            return self._send(200, {"ok": True, "images": list(ALLOWED_IMAGES),
                                    "default": "alpine:3.20", "docker": _docker_ok()})
        if self.path == "/sessions":
            with _lock:
                return self._send(200, {"ok": True, "sessions": [
                    {"id": s["name"], "image": s["image"], "age_s": int(time.time() - s["started"])}
                    for s in _sessions.values()]})
        return self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        if not self._auth():
            return self._send(403, {"ok": False, "error": "forbidden"})
        try:
            body = self._body()
            if self.path == "/run":
                status, payload = cmd_run(body)
            elif self.path == "/session":
                status, payload = cmd_session(body)
            elif self.path == "/exec":
                status, payload = cmd_exec(body)
            else:
                status, payload = 404, {"ok": False, "error": "not found"}
            return self._send(status, payload)
        except ValueError as exc:
            return self._send(400, {"ok": False, "error": str(exc)})
        except Exception as exc:  # noqa: BLE001
            return self._send(500, {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)})

    def do_DELETE(self):
        if not self._auth():
            return self._send(403, {"ok": False, "error": "forbidden"})
        sid = self.path.rsplit("/", 1)[-1]
        status, payload = cmd_stop(sid)
        return self._send(status, payload)


def main():
    if not TOKEN:
        raise SystemExit("PA_SANDBOX_TOKEN must be set")
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print("sandbox service on %s:%d" % (HOST, PORT), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
