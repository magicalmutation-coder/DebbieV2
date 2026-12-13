"""Local Whisper service for DebbieV2's transcribe module (Zap-first).

Binds 0.0.0.0:8098, one GPU model resident, one request at a time. The agent's
container reaches it as http://host.docker.internal:8098, the same way it
reaches Ollama. Auth is a shared key in key.txt beside this file; without it
anyone on the LAN could make the GPU spin.

POST /transcribe  (raw audio bytes, Content-Type ignored)
  -> {"ok":true,"text":...,"language":...,"duration":...,
      "took":...,"segments":[{"start":..,"end":..,"text":..}]}

GET /health -> {"ok":true,"model":...,"device":...}

The decoder is PyAV directly (faster-whisper's own wrapper is pinned to an
older av API); the model is CTranslate2, which is why the CUDA DLL directories
are added explicitly - Python 3.8+ no longer searches PATH for extension
dependencies.
"""

import json
import os
import tempfile
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
os.add_dll_directory(os.path.join(HERE, ".venv", "Lib", "site-packages", "nvidia", "cublas", "bin"))
os.add_dll_directory(os.path.join(HERE, ".venv", "Lib", "site-packages", "nvidia", "cudnn", "bin"))

import av
import numpy as np
from faster_whisper import WhisperModel

MODEL_NAME = os.environ.get("WHISPER_MODEL", "small.en")
COMPUTE = os.environ.get("WHISPER_COMPUTE", "int8_float16")
PORT = int(os.environ.get("WHISPER_PORT", "8098"))
MAX_BYTES = 500 * 1024 * 1024

KEY = ""
key_path = os.path.join(HERE, "key.txt")
if os.path.exists(key_path):
    KEY = open(key_path, "r", encoding="utf-8").read().strip()

print("loading %s (%s)..." % (MODEL_NAME, COMPUTE), flush=True)
MODEL = WhisperModel(MODEL_NAME, device="cuda", compute_type=COMPUTE)
DEVICE = MODEL.model.device
print("ready on %s, port %d" % (DEVICE, PORT), flush=True)

LOCK = threading.Lock()


def decode_16k_mono(path):
    with av.open(path) as container:
        stream = container.streams.audio[0]
        resampler = av.AudioResampler(format="s16", layout="mono", rate=16000)
        chunks = []
        for frame in container.decode(stream):
            for out in resampler.resample(frame):
                chunks.append(out.to_ndarray().reshape(-1))
    if not chunks:
        return np.zeros(0, dtype=np.float32)
    return np.concatenate(chunks).astype(np.float32) / 32768.0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._json(200, {"ok": True, "model": MODEL_NAME, "device": DEVICE})
        else:
            self._json(404, {"ok": False, "error": "no such route"})

    def do_POST(self):
        if self.path != "/transcribe":
            self._json(404, {"ok": False, "error": "no such route"})
            return
        if KEY and self.headers.get("X-Whisper-Key", "") != KEY:
            self._json(401, {"ok": False, "error": "bad key"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            self._json(400, {"ok": False, "error": "empty body"})
            return
        if length > MAX_BYTES:
            self._json(413, {"ok": False, "error": "audio too large"})
            return
        tmp = tempfile.NamedTemporaryFile(delete=False, suffix=".audio")
        try:
            remaining = length
            while remaining > 0:
                chunk = self.rfile.read(min(1 << 20, remaining))
                if not chunk:
                    break
                tmp.write(chunk)
                remaining -= len(chunk)
            tmp.close()
            started = time.time()
            audio = decode_16k_mono(tmp.name)
            if len(audio) < 16000:
                self._json(400, {"ok": False, "error": "no audio decoded"})
                return
            with LOCK:
                segments, info = MODEL.transcribe(
                    audio,
                    beam_size=1,
                    language="en",
                    vad_filter=True,
                    condition_on_previous_text=False,
                )
                out = []
                for seg in segments:
                    out.append({
                        "start": round(seg.start, 2),
                        "end": round(seg.end, 2),
                        "text": seg.text.strip(),
                    })
            text = " ".join(s["text"] for s in out if s["text"]).strip()
            self._json(200, {
                "ok": True,
                "text": text,
                "language": info.language,
                "duration": round(info.duration, 2),
                "took": round(time.time() - started, 2),
                "model": MODEL_NAME,
                "segments": out,
            })
        except Exception as exc:
            traceback.print_exc()
            self._json(500, {"ok": False, "error": str(exc)})
        finally:
            try:
                os.unlink(tmp.name)
            except OSError:
                pass


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print("listening on 0.0.0.0:%d" % PORT, flush=True)
    server.serve_forever()
