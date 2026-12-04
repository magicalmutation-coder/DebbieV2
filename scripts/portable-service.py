#!/usr/bin/env python3
"""pa-portable - the host side of "copy this install to another machine".

The agent container has no Docker socket (deliberately: Docker control is root on
the host), so it cannot run `docker save` itself. This service does, over a narrow
allowlisted HTTP surface with a shared token, exactly like pa-sandbox.

    GET  /status          is a bundle there, is one being built, what is in it
    POST /bundle          build one now (export-portable.sh, ~10 minutes)
    GET  /file/<name>     stream one allowlisted file from the bundle

Bind is the docker bridge address, not 127.0.0.1: the container reaches the host
as host.docker.internal (172.17.0.1), and a loopback bind is invisible to it.
"""
import hmac
import json
import os
import pathlib
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PA_PORTABLE_PORT", "7798"))
BIND = os.environ.get("PA_PORTABLE_BIND", "172.17.0.1")
TOKEN = os.environ.get("PA_PORTABLE_TOKEN", "")
DIR = pathlib.Path(os.environ.get("PA_PORTABLE_DIR", "/home/operator/debbiev2-portable"))
REPO = pathlib.Path(os.environ.get("PA_PORTABLE_REPO", "/home/operator/DebbieV2"))
SCRIPT = REPO / "scripts" / "export-portable.sh"

# Only these can be downloaded. A path from the request is never joined blindly.
ALLOW = {
    "image.tar", "state.tar.gz", "docker-compose.yml", "env.original",
    "SHA256SUMS", "PORTABLE.md", "import-portable.sh", "backup-data.sh",
    "sandbox-service.py",
}

STATE = pathlib.Path(os.environ.get("PA_PORTABLE_STATE", str(DIR / ".state.json")))

_lock = threading.Lock()
_building = False
_build_started = 0.0
_build_text = ""
_build_ok = None


def _load_state():
    global _build_text, _build_ok, _build_started
    try:
        d = json.loads(STATE.read_text(encoding="utf-8"))
        _build_text = str(d.get("text") or "")
        _build_ok = d.get("ok")
        _build_started = float(d.get("started") or 0)
    except Exception:
        pass


def _save_state():
    try:
        STATE.parent.mkdir(parents=True, exist_ok=True)
        STATE.write_text(json.dumps({"text": _build_text, "ok": _build_ok,
                                     "started": _build_started}), encoding="utf-8")
    except Exception:
        pass


def _files():
    out = []
    if DIR.is_dir():
        for p in sorted(DIR.iterdir()):
            if p.is_file() and not p.name.startswith("."):
                out.append({"name": p.name, "size": p.stat().st_size,
                            "mtime": int(p.stat().st_mtime)})
    return out


def status():
    files = _files()
    biggest = max((f["mtime"] for f in files), default=0)
    return {
        "ok": True,
        "dir": str(DIR),
        "exists": any(f["name"] == "image.tar" for f in files)
                  and any(f["name"] == "state.tar.gz" for f in files),
        "building": _building,
        "buildStarted": _build_started,
        "lastBuildOk": _build_ok,
        "lastBuildText": _build_text[-4000:],
        "created": biggest,
        "total": sum(f["size"] for f in files),
        "files": files,
        "script": str(SCRIPT),
        "scriptPresent": SCRIPT.is_file(),
    }


def build():
    global _building, _build_started, _build_text, _build_ok
    with _lock:
        if _building:
            return 409, {"ok": False, "error": "a bundle is already being built"}
        if not SCRIPT.is_file():
            return 500, {"ok": False, "error": "export script missing: %s" % SCRIPT}
        _building = True
        _build_started = time.time()
        _build_text = "started"
        _build_ok = None
        _save_state()

    def run():
        global _building, _build_text, _build_ok
        try:
            proc = subprocess.run(["bash", str(SCRIPT), str(DIR)], cwd=str(REPO),
                                  capture_output=True, text=True, timeout=3600)
            text = (proc.stdout or "") + ("\n" + proc.stderr if proc.stderr else "")
            ok = proc.returncode == 0
        except Exception as exc:  # never leave the flag stuck
            text = "failed: %s" % exc
            ok = False
        with _lock:
            _building = False
            _build_text = text.strip()[-4000:]
            _build_ok = ok
            _save_state()

    threading.Thread(target=run, daemon=True).start()
    return 202, {"ok": True, "started": True, "at": _build_started}


class Handler(BaseHTTPRequestHandler):
    server_version = "pa-portable/1"
    protocol_version = "HTTP/1.1"

    def _auth(self):
        if not TOKEN:
            return False
        got = self.headers.get("X-Token", "")
        return hmac.compare_digest(got, TOKEN)

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0].rstrip("/") or "/"
        if path == "/":
            return self._json(200, {"name": "pa-portable", "endpoints": ["/status", "/bundle", "/file/<name>"]})
        if not self._auth():
            return self._json(401, {"ok": False, "error": "bad token"})
        if path == "/status":
            return self._json(200, status())
        if path.startswith("/file/"):
            name = path[len("/file/"):]
            if name not in ALLOW:
                return self._json(404, {"ok": False, "error": "not an allowlisted file"})
            p = DIR / name
            if not p.is_file():
                return self._json(404, {"ok": False, "error": "not built yet"})
            size = p.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.send_header("Content-Disposition", 'attachment; filename="%s"' % name)
            self.end_headers()
            with p.open("rb") as fh:
                shutil.copyfileobj(fh, self.wfile, 1024 * 1024)
            return
        return self._json(404, {"ok": False, "error": "no such endpoint"})

    def do_POST(self):
        path = self.path.split("?")[0].rstrip("/")
        if not self._auth():
            return self._json(401, {"ok": False, "error": "bad token"})
        if path == "/bundle":
            code, obj = build()
            return self._json(code, obj)
        return self._json(404, {"ok": False, "error": "no such endpoint"})

    def log_message(self, fmt, *args):
        try:
            with open("/home/operator/.local/state/pa-portable.log", "a", encoding="utf-8") as fh:
                fh.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), fmt % args))
        except Exception:
            pass


if __name__ == "__main__":
    _load_state()
    DIR.mkdir(parents=True, exist_ok=True)
    if not TOKEN:
        raise SystemExit("PA_PORTABLE_TOKEN is required")
    print("pa-portable on %s:%d, bundle %s" % (BIND, PORT, DIR), flush=True)
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
