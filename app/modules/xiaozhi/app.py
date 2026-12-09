"""xiaozhi - the ESP32 voice path, rescued from DebbieBot v1.

The xiaozhi-esp32 board fetches a config at boot and then streams Opus audio over a
WebSocket to whatever URL that config named. In v1 that was a Node module
(server-modules/xiaozhi.js) talking to DebbieBot; here it is this app, and the
agent it talks to is PowerAgent's own job API, so the board gets the real agent
and its tools rather than a chat completion.

Three parts, each replaceable on its own:

    stt   16 kHz PCM  -> text   (faster-whisper in the Piper venv, if installed)
    agent text        -> reply  (POST /api/agent/jobs, the full agent)
    tts   text        -> 24 kHz PCM (Piper, which the image already ships)

When STT is not installed the app still runs: the device is told so, the status
route says so, and the pipeline starts working the day the model lands. That is
deliberate - a voice path that silently ignores speech is worse than one that
admits it cannot hear yet.

The device port is a raw listener on the LAN. A board cannot sign in, so there is
no dashboard session on it by design; the dashboard reaches this app on its own
loopback port like every other Python app.
"""

import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App  # noqa: E402
import device_server  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
app = App(
    "xiaozhi",
    version="1.0",
    label="Xiaozhi",
    description="The ESP32 voice path: a board's Opus audio in, the agent's answer spoken back.",
)

DEVICE_PORT = int(os.environ.get("XIAOZHI_PORT") or 13400)
PIPER_BIN = os.environ.get("XIAOZHI_PIPER") or "/app/.venv-piper/bin/piper"
PIPER_PYTHON = os.environ.get("XIAOZHI_PIPER_PYTHON") or "/app/.venv-piper/bin/python"
VOICES_DIR = os.environ.get("XIAOZHI_VOICES") or "/data/media/piper-voices"
WHISPER_MODELS = (
    os.environ.get("XIAOZHI_WHISPER_MODELS")
    or os.environ.get("WHISPER_MODEL_DIR")
    or "/data/media/whisper-models"
)
WHISPER_MODEL = os.environ.get("XIAOZHI_WHISPER_MODEL") or "base.en"
KEY_FILE = os.environ.get("XIAOZHI_KEY_FILE") or "/data/xiaozhi.json"
WHISPER_TIMEOUT = int(os.environ.get("XIAOZHI_WHISPER_TIMEOUT") or 90)
SELF_URL = os.environ.get("XIAOZHI_SELF_URL") or (
    "http://127.0.0.1:" + str(os.environ.get("PA_UI_PORT") or 7795)
)
AGENT_TIMEOUT = int(os.environ.get("XIAOZHI_AGENT_TIMEOUT") or 60)
TEST_BRAIN = os.environ.get("XIAOZHI_TEST_BRAIN") == "1"
LOG_NAME = "device.log"

_server = None
_server_error = ""
_token_cache = {"at": 0.0, "value": ""}
_available_cache = {"at": 0.0, "stt": None}


# ------------------------------------------------------------------- logging
def log(msg):
    r"""One line per event, to the app's log file and stderr.

    `jobs\apps\xiaozhi.log.err` is where a Python app's stderr goes, so a device
    problem is visible in the same place as the app's own lifecycle. The file is
    small and capped by rotation on start, not appended forever.
    """
    line = "%s %s" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), msg)
    try:
        print(line, file=sys.stderr, flush=True)
    except Exception:
        pass
    try:
        log_path = app.data_path(LOG_NAME)
    except Exception:
        log_path = os.path.join(tempfile.gettempdir(), LOG_NAME)
    try:
        size = os.path.getsize(log_path) if os.path.exists(log_path) else 0
        if size > 512 * 1024:
            os.replace(log_path, log_path + ".1")
    except Exception:
        pass
    try:
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except Exception:
        pass


# ------------------------------------------------------------------- settings
def state():
    return app.read_json("state.json", {}) or {}


def voices():
    """Installed Piper voices, as ids (`en_GB-alan-medium`) rather than filenames."""
    try:
        names = [
            f[:-5] for f in os.listdir(VOICES_DIR)
            if f.endswith(".onnx") and os.path.exists(os.path.join(VOICES_DIR, f + ".json"))
        ]
    except OSError:
        return []
    return sorted(names)


def current_voice():
    saved = str(state().get("voice") or "").strip()
    if saved and saved in voices():
        return saved
    installed = voices()
    return installed[0] if installed else ""


# ------------------------------------------------------------------- availability
def stt_available(force=False):
    """Is there an interpreter that can import faster_whisper?

    Cached for a minute: the agent asks /status often, and spawning Python each
    time would be a busy loop. A model that is installed later is picked up by the
    next cache expiry, with no restart.
    """
    now = time.time()
    if not force and _available_cache["stt"] is not None and now - _available_cache["at"] < 60:
        return _available_cache["stt"]
    ok = False
    if TEST_BRAIN:
        ok = True
    elif os.path.exists(PIPER_PYTHON):
        try:
            r = subprocess.run(
                [PIPER_PYTHON, "-c", "import faster_whisper"],
                capture_output=True, timeout=20,
            )
            ok = r.returncode == 0
        except Exception:
            ok = False
    _available_cache["stt"] = ok
    _available_cache["at"] = now
    return ok


def tts_available():
    return bool(os.path.exists(PIPER_BIN) and current_voice())


# ------------------------------------------------------------------- the device key
def device_key():
    """The key a board carries in its URL, because it cannot sign in.

    `XIAOZHI_KEY` (or the `XIAOZHI_TOKEN` spelling the container docs use) wins;
    otherwise one is generated once into `/data/xiaozhi.json` and reused, so a
    reboot does not silently invalidate the URL already in the board's NVS.
    """
    forced = (os.environ.get("XIAOZHI_KEY") or os.environ.get("XIAOZHI_TOKEN") or "").strip()
    if forced:
        return forced
    key = ""
    try:
        if os.path.exists(KEY_FILE):
            with open(KEY_FILE, "r", encoding="utf-8") as fh:
                key = str((json.load(fh) or {}).get("key") or "").strip()
    except Exception as exc:
        log("could not read the device key: %s" % exc)
    if key:
        return key
    key = secrets.token_urlsafe(18)
    try:
        os.makedirs(os.path.dirname(KEY_FILE) or ".", exist_ok=True)
        with open(KEY_FILE, "w", encoding="utf-8") as fh:
            json.dump({"key": key, "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, fh)
        try:
            os.chmod(KEY_FILE, 0o600)
        except OSError:
            pass
        log("generated a device key in %s" % KEY_FILE)
    except Exception as exc:
        log("could not save the device key, it will change on restart: %s" % exc)
    return key


def board_url():
    """What to type into the board: the OTA URL, with the key it must send back."""
    host = (os.environ.get("PA_LAN_IP") or "<your-lan-ip>").strip()
    return "http://%s:%d/xiaozhi/ota/?key=%s" % (host, DEVICE_PORT, urllib.parse.quote(device_key()))


# ------------------------------------------------------------------- STT
def transcribe(pcm, rate=16000):
    if TEST_BRAIN:
        return "what is on my calendar"
    if not stt_available():
        raise RuntimeError("speech recognition is not installed (faster-whisper)")
    import wave

    fd, wav_path = tempfile.mkstemp(suffix=".wav")
    os.close(fd)
    try:
        with wave.open(wav_path, "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(rate)
            w.writeframes(pcm)
        cmd = [PIPER_PYTHON, os.path.join(HERE, "whisper_stt.py"), wav_path, WHISPER_MODEL, WHISPER_MODELS]
        r = subprocess.run(cmd, capture_output=True, timeout=WHISPER_TIMEOUT)
        out = (r.stdout or b"").decode("utf-8", "replace").strip()
        if r.returncode != 0:
            err = (r.stderr or b"").decode("utf-8", "replace").strip().splitlines()
            raise RuntimeError(err[-1] if err else "whisper exited %d" % r.returncode)
        return out
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


# ------------------------------------------------------------------- agent
def self_token():
    """The shared token the bridges use, read from the running app.

    Loopback is open when the operator has not turned that off, so this normally
    costs one request and no credential. When it is closed, XIAOZHI_TOKEN is the
    explicit way in; there is no password stored anywhere either way.
    """
    forced = os.environ.get("XIAOZHI_TOKEN", "").strip()
    if forced:
        return forced
    now = time.time()
    if _token_cache["value"] and now - _token_cache["at"] < 600:
        return _token_cache["value"]
    token = ""
    try:
        with urllib.request.urlopen(SELF_URL + "/api/config", timeout=8) as r:
            doc = json.loads(r.read().decode("utf-8"))
        token = str((doc.get("auth") or {}).get("token") or "")
    except Exception as exc:
        log("could not read the shared token: %s" % exc)
    _token_cache["value"] = token
    _token_cache["at"] = now
    return token


def _call(path, payload=None, method="GET", timeout=20):
    body = None if payload is None else json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(SELF_URL + path, data=body, method=method)
    req.add_header("Content-Type", "application/json")
    token = self_token()
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def ask_agent(text, timeout=AGENT_TIMEOUT):
    """Run the full agent and return its answer text.

    A voice turn waits for a job rather than a chat completion, because "turn the
    hall light off" is a tool call, and /api/chat is the model proxy with no tools.
    The job's `live` field is the assistant text; the steps are the fallback for a
    job that finished between polls.
    """
    if TEST_BRAIN:
        return "It is noon and the hall light is on."
    started = _call("/api/agent/jobs", {
        "objective": text,
        "maxSeconds": max(20, min(120, timeout)),
        # The operator's decision (2026-12-09): a board in a room auto-approves.
        # Every MCP tool is `ask`, so without this a voice turn can talk about the
        # lights but cannot switch them - and it is the same choice the dashboard's
        # YOLO toggle makes, made once, deliberately, for this device.
        "autoApprove": True,
    }, "POST", timeout=25)
    job_id = str(started.get("id") or "")
    if not job_id:
        raise RuntimeError("the agent did not return a job id")
    deadline = time.time() + timeout
    status = "queued"
    view = started.get("job") or {}
    while time.time() < deadline:
        time.sleep(0.7)
        doc = _call("/api/agent/jobs/" + urllib.parse.quote(job_id), None, "GET", timeout=15)
        view = doc.get("job") or {}
        status = str(view.get("status") or "")
        if status not in ("queued", "running", "waiting_approval"):
            break
    if status in ("queued", "running", "waiting_approval"):
        raise RuntimeError("the agent is still working on that")
    if view.get("error"):
        raise RuntimeError(str(view.get("error")))
    live = str(view.get("live") or "").strip()
    if live:
        return live
    answer = ""
    for step in (view.get("steps") or []):
        if isinstance(step, dict) and str(step.get("kind")) == "assistant":
            text_out = str(step.get("text") or "").strip()
            if text_out:
                answer = text_out
    if not answer:
        raise RuntimeError("the agent finished without an answer")
    return answer


# ------------------------------------------------------------------- TTS
def speak(text, voice=None):
    """Piper -> 24 kHz mono PCM16, which is what the device's decoder expects.

    Piper writes the voice's own rate (22050 for the en_GB voices), so ffmpeg does
    the one resample. Doing it here rather than on the board means any voice works.
    """
    voice = voice or current_voice()
    if not voice:
        raise RuntimeError("no Piper voice is installed")
    model = os.path.join(VOICES_DIR, voice + ".onnx")
    if not os.path.exists(model):
        raise RuntimeError("voice model not found: %s" % model)
    if not os.path.exists(PIPER_BIN):
        raise RuntimeError("piper is not installed at %s" % PIPER_BIN)
    fd, wav_path = tempfile.mkstemp(suffix=".wav")
    os.close(fd)
    try:
        r = subprocess.run(
            [PIPER_BIN, "-m", model, "-f", wav_path],
            input=str(text).encode("utf-8"), capture_output=True, timeout=60,
        )
        if r.returncode != 0 or not os.path.getsize(wav_path):
            err = (r.stderr or b"").decode("utf-8", "replace").strip().splitlines()
            raise RuntimeError(err[-1] if err else "piper produced no audio")
        ff = shutil.which("ffmpeg")
        if not ff:
            raise RuntimeError("ffmpeg is not installed, so the voice cannot be resampled")
        out = subprocess.run(
            [ff, "-loglevel", "error", "-i", wav_path,
             "-f", "s16le", "-acodec", "pcm_s16le", "-ar", "24000", "-ac", "1", "pipe:1"],
            capture_output=True, timeout=60,
        )
        if out.returncode != 0 or not out.stdout:
            raise RuntimeError("ffmpeg could not resample the voice")
        return out.stdout
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


# ------------------------------------------------------------------- the listener
def start_device_server():
    global _server, _server_error
    if _server is not None:
        return _server
    if os.environ.get("XIAOZHI_DISABLE") == "1":
        _server_error = "disabled by XIAOZHI_DISABLE"
        return None
    try:
        _server = device_server.DeviceServer(
            DEVICE_PORT, stt=transcribe, agent=ask_agent, tts=speak,
            key=device_key(), log=log,
        )
        _server.start()
        _server_error = ""
        log("device server up on port %d (%s)" % (DEVICE_PORT, "voice" if stt_available() else "no stt"))
    except Exception as exc:
        _server = None
        _server_error = str(exc)
        log("device server failed to start: %s" % exc)
    return _server


# ------------------------------------------------------------------- routes
@app.route("GET", "/status")
def r_status(_req):
    srv = _server
    return {
        "ok": True,
        "running": bool(srv and srv.running),
        "port": DEVICE_PORT,
        "error": _server_error,
        "boards": len(srv.boards) if srv else 0,
        "sessions": [
            {"id": b.session_id, "addr": "%s:%s" % b.addr, "turns": b.turns,
             "uptime": int(time.time() - b.started)}
            for b in (srv.boards if srv else [])
        ],
        "stt": stt_available(),
        "tts": tts_available(),
        "voice": current_voice(),
        "voices": voices(),
        "agent": SELF_URL,
        "key": device_key(),
        "board_url": board_url(),
        "last_event": srv.last_event if srv else "",
    }


@app.route("GET", "/config")
def r_config(_req):
    return {
        "ok": True,
        "voice": current_voice(),
        "voices": voices(),
        "port": DEVICE_PORT,
        "ota": "/xiaozhi/ota/",
        "websocket": "/xiaozhi/v1/",
        "stt_model": WHISPER_MODEL,
        "stt": stt_available(),
        "tts": tts_available(),
    }


@app.route("POST", "/config")
def r_set_config(req):
    body = req.json or {}
    voice = str(body.get("voice") or "").strip()
    if voice and voice not in voices():
        return {"ok": False, "error": "no such voice: %s" % voice}
    st = state()
    if voice:
        st["voice"] = voice
    app.write_json("state.json", st)
    return {"ok": True, "voice": current_voice()}


@app.route("POST", "/say")
def r_say(req):
    text = str((req.json or {}).get("text") or "").strip()
    if not text:
        return {"ok": False, "error": "text is required"}
    srv = _server
    if not srv or not srv.running:
        return {"ok": False, "error": _server_error or "the device server is not running"}
    if not tts_available():
        return {"ok": False, "error": "no Piper voice is installed"}
    sent = srv.say(text)
    return {"ok": True, "boards": sent}


@app.route("POST", "/test-tts")
def r_test_tts(req):
    text = str((req.json or {}).get("text") or "The voice path is working.").strip()
    if not tts_available():
        return {"ok": False, "error": "no Piper voice is installed"}
    started = time.time()
    pcm = speak(text)
    return {
        "ok": True,
        "seconds": round(len(pcm) / 2 / 24000.0, 2),
        "bytes": len(pcm),
        "ms": int((time.time() - started) * 1000),
        "voice": current_voice(),
    }


# ------------------------------------------------------------------- tools
@app.tool(
    "xiaozhi_status",
    policy="allow",
    description="The ESP32 voice endpoint: whether the board listener is up, which boards are connected, whether speech recognition and Piper are installed, and the last thing it heard.",
    parameters={"type": "object", "properties": {}, "required": []},
)
def t_status(_args):
    srv = _server
    if not srv:
        return "The voice endpoint is not running: %s" % (_server_error or "not started")
    lines = [
        "listening on port %d: %s" % (DEVICE_PORT, "up" if srv.running else "down"),
        "boards connected: %d" % len(srv.boards),
        "speech recognition: %s" % ("installed" if stt_available() else "not installed"),
        "text to speech: %s" % (("installed (%s)" % current_voice()) if tts_available() else "no voice"),
        "last event: %s" % (srv.last_event or "nothing yet"),
    ]
    return "\n".join(lines)


@app.tool(
    "xiaozhi_say",
    policy="ask",
    description="Speak a short sentence out of the ESP32 board's speaker. Use it for a deliberate announcement, not for routine replies - the board answers speech by itself.",
    parameters={
        "type": "object",
        "properties": {"text": {"type": "string", "description": "What to say"}},
        "required": ["text"],
    },
)
def t_say(args):
    text = str((args or {}).get("text") or "").strip()
    if not text:
        return "Nothing to say."
    srv = _server
    if not srv or not srv.running:
        return "The voice endpoint is not running: %s" % (_server_error or "not started")
    if not tts_available():
        return "No Piper voice is installed, so the board cannot speak."
    sent = srv.say(text)
    if not sent:
        return "No board is connected right now."
    return "Spoken on %d board(s)." % sent


if __name__ == "__main__":
    start_device_server()
    try:
        app.serve()
    finally:
        if _server is not None:
            _server.stop()
