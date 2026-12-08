"""Self-test for the xiaozhi voice path: no board, no model, no network.

Runs the real app and speaks to it the way the firmware does - an HTTP config
fetch, a WebSocket handshake, a hello, then Opus frames - and asserts the whole
round trip comes back: the transcript, the tts start/sentence/stop sequence and
the Opus frames themselves.

The brain is stubbed (XIAOZHI_TEST_BRAIN=1) so the test needs no faster-whisper
and no agent; Piper, ffmpeg and libopus are real, because those are the parts
most likely to be missing or misconfigured in an image.

    python3 test_xiaozhi.py
"""

import base64
import json
import math
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import device_server as ds  # noqa: E402

FAILS = []


def check(name, got, want):
    if got == want:
        print("PASS  %s" % name)
        return
    print("FAIL  %s\n      got:  %r\n      want: %r" % (name, got, want))
    FAILS.append(name)


def check_true(name, value, detail=""):
    check(name, bool(value), True)
    if not value and detail:
        print("      %s" % detail)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def http_json(url, payload=None, method="GET", timeout=20):
    body = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(url, data=body, method=method)
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


class MiniBoard:
    """Enough of the firmware's WebSocket client to prove the server side."""

    def __init__(self, port, path="/xiaozhi/v1/"):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=60)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(
            (
                "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\n"
                "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
                "Sec-WebSocket-Version: 13\r\n\r\n" % (path, port, key)
            ).encode()
        )
        head = b""
        while b"\r\n\r\n" not in head:
            head += self.sock.recv(4096)
        status = head.split(b"\r\n", 1)[0].decode()
        if "101" not in status:
            raise RuntimeError("handshake failed: %s" % status)

    def send(self, opcode, payload=b""):
        mask = os.urandom(4)
        n = len(payload)
        header = bytearray([0x80 | opcode])
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header += struct.pack(">H", n)
        else:
            header.append(0x80 | 127)
            header += struct.pack(">Q", n)
        masked = bytes(payload[i] ^ mask[i % 4] for i in range(n))
        self.sock.sendall(bytes(header) + mask + masked)

    def text(self, obj):
        self.send(0x1, json.dumps(obj).encode())

    def binary(self, payload):
        self.send(0x2, payload)

    def read(self, timeout=90):
        self.sock.settimeout(timeout)
        return ds.read_frame(self.sock)

    def close(self):
        try:
            self.send(0x8, b"")
        except Exception:
            pass
        try:
            self.sock.close()
        except Exception:
            pass


def speech_pcm(frames, amplitude=7000, freq=220.0, rate=16000):
    """A tone loud enough to clear the VAD, so the test does not depend on a WAV."""
    out = bytearray()
    for f in range(frames):
        for i in range(ds.FRAME_SAMPLES):
            t = (f * ds.FRAME_SAMPLES + i) / rate
            out += struct.pack("<h", int(amplitude * math.sin(2 * math.pi * freq * t)))
    return bytes(out)


def silence_pcm(frames):
    return b"\x00\x00" * (ds.FRAME_SAMPLES * frames)


def stt_roundtrip():
    """Speak a sentence with Piper, read it back with faster-whisper.

    Optional on purpose: a build without network has no model, and the stub brain
    covers the rest of the pipeline. This is the only check that exercises the
    real speech-in path, so it runs whenever the image has what it needs.
    """
    py = os.environ.get("XIAOZHI_PIPER_PYTHON", "/app/.venv-piper/bin/python")
    piper = os.environ.get("XIAOZHI_PIPER", "/app/.venv-piper/bin/piper")
    voices = os.environ.get("XIAOZHI_VOICES", "/data/media/piper-voices")
    models = (
        os.environ.get("XIAOZHI_WHISPER_MODELS")
        or os.environ.get("WHISPER_MODEL_DIR")
        or "/data/media/whisper-models"
    )
    if not (os.path.exists(py) and os.path.exists(piper)):
        return "skip", "piper is not installed"
    try:
        probe = subprocess.run([py, "-c", "import faster_whisper"], capture_output=True, timeout=30)
    except Exception as exc:
        return "skip", "could not probe faster-whisper: %s" % exc
    if probe.returncode != 0:
        return "skip", "faster-whisper is not installed"
    try:
        names = sorted(f for f in os.listdir(voices) if f.endswith(".onnx"))
    except OSError:
        names = []
    if not names:
        return "skip", "no Piper voice to speak with"

    phrase = "the quick brown fox jumps over the lazy dog"
    wav = os.path.join(tempfile.mkdtemp(prefix="xiaozhi-stt-"), "spoken.wav")
    try:
        spoken = subprocess.run(
            [piper, "-m", os.path.join(voices, names[0]), "-f", wav],
            input=phrase.encode(), capture_output=True, timeout=90,
        )
        if spoken.returncode != 0 or not os.path.getsize(wav):
            return "fail", "piper produced no audio: %s" % (spoken.stderr or b"").decode()[-200:]
        heard = subprocess.run(
            [py, os.path.join(HERE, "whisper_stt.py"), wav, "base.en", models],
            capture_output=True, timeout=180,
        )
        if heard.returncode != 0:
            return "fail", "whisper exited %d: %s" % (
                heard.returncode, (heard.stderr or b"").decode()[-300:])
        text = (heard.stdout or b"").decode().strip().lower()
        if "quick" in text and "fox" in text:
            return "pass", text
        return "fail", "heard %r" % text
    except Exception as exc:
        return "fail", "%s: %s" % (type(exc).__name__, exc)
    finally:
        shutil.rmtree(os.path.dirname(wav), ignore_errors=True)


def main():
    print("--- helpers ---")
    check("long reply keeps three sentences",
          ds.to_spoken_reply("One. Two. Three. Four. Five."), "One. Two. Three.")
    check("markdown is stripped", ds.to_spoken_reply("**hi** there"), "hi there")
    check("emoji is stripped", ds.to_spoken_reply("done \U0001F600"), "done")
    check("empty stays empty", ds.to_spoken_reply("   "), "")
    check_true("silence has no rms", ds.pcm_rms(silence_pcm(1)) == 0)
    check_true("a tone has rms", ds.pcm_rms(speech_pcm(1)) > 3000)

    print("--- speech out and back in (optional) ---")
    state, detail = stt_roundtrip()
    if state == "pass":
        print("PASS  piper spoken audio transcribes back (%s)" % detail)
    elif state == "skip":
        print("SKIP  speech round trip: %s" % detail)
    else:
        print("FAIL  speech round trip: %s" % detail)
        FAILS.append("speech round trip")

    try:
        from libopus import Decoder, Encoder
    except Exception as exc:
        print("FAIL  libopus is not usable: %s" % exc)
        FAILS.append("libopus")
        return finish()

    enc = Encoder(16000, 1, ds.FRAME_SAMPLES)
    dec = Decoder(16000, 1)
    pcm = speech_pcm(1)
    packet = enc.encode(pcm)
    back = dec.decode(packet, ds.FRAME_SAMPLES)
    enc.close()
    dec.close()
    check_true("opus round-trips a frame", len(back) == len(pcm), "got %d bytes" % len(back))

    print("--- start the app ---")
    papy_port = free_port()
    device_port = free_port()
    data = tempfile.mkdtemp(prefix="xiaozhi-test-")
    env = dict(os.environ)
    env.update({
        "PAPY_PORT": str(papy_port),
        "PAPY_DATA": data,
        "PAPY_HOST": "127.0.0.1",
        "XIAOZHI_PORT": str(device_port),
        "XIAOZHI_TEST_BRAIN": "1",
        "XIAOZHI_KEY_FILE": os.path.join(data, "xiaozhi.json"),
    })
    proc = subprocess.Popen(
        [sys.executable, os.path.join(HERE, "app.py")],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    base = "http://127.0.0.1:%d" % papy_port
    up = False
    for _ in range(80):
        time.sleep(0.25)
        if proc.poll() is not None:
            break
        try:
            http_json(base + "/api/health", timeout=2)
            up = True
            break
        except Exception:
            pass
    check_true("the app answers /api/health", up)
    if not up:
        out, err = proc.communicate(timeout=10)
        print((err or b"").decode()[-1500:])
        return finish()

    try:
        print("--- status and config ---")
        st = http_json(base + "/status")
        check_true("the device listener is running", st.get("running"), st.get("error", ""))
        check_true("it says speech-in is available (test brain)", st.get("stt"))
        check_true("piper reports a voice", st.get("tts"), "no voice installed")
        check_true("the voice list is not empty", st.get("voices"))
        check("the device port is the one asked for", st.get("port"), device_port)

        cfg = http_json(base + "/config")
        check("the config names the websocket path", cfg.get("websocket"), "/xiaozhi/v1/")

        key = str(st.get("key") or "")
        check_true("the app has a device key", key)
        check_true("the board url carries that key", key in str(st.get("board_url") or ""))

        print("--- the board's boot config ---")
        ota_plain = "http://127.0.0.1:%d/xiaozhi/ota/" % device_port
        try:
            urllib.request.urlopen(ota_plain, timeout=10).read()
            check("ota without the key is refused", "answered", "401")
        except urllib.error.HTTPError as exc:
            check("ota without the key is refused", exc.code, 401)
        with urllib.request.urlopen(
            ota_plain + "?key=" + urllib.parse.quote(key), timeout=10
        ) as r:
            ota = json.loads(r.read().decode())
        url = str((ota.get("websocket") or {}).get("url") or "")
        check_true("ota names a ws url", url.startswith("ws://"), url)
        check_true("ota url points at the device port", (":%d/" % device_port) in url, url)
        check_true("ota url carries the key", ("key=" + urllib.parse.quote(key)) in url, url)

        try:
            MiniBoard(device_port, "/xiaozhi/v1/")
            check("websocket without the key is refused", "101", "401")
        except RuntimeError as exc:
            check_true("websocket without the key is refused", "401" in str(exc), str(exc))

        print("--- hello ---")
        board = MiniBoard(device_port, "/xiaozhi/v1/?key=" + urllib.parse.quote(key))
        board.text({
            "type": "hello", "version": 1, "transport": "websocket",
            "audio_params": {"format": "opus", "sample_rate": 16000,
                             "channels": 1, "frame_duration": 60},
        })
        opcode, payload = board.read()
        hello = json.loads(payload.decode())
        check("hello is a text frame", opcode, 0x1)
        check("hello type", hello.get("type"), "hello")
        check("hello transport", hello.get("transport"), "websocket")
        check("output rate is the device codec rate",
              (hello.get("audio_params") or {}).get("sample_rate"), 24000)
        check("output format", (hello.get("audio_params") or {}).get("format"), "opus")

        print("--- a spoken turn ---")
        board.text({"type": "listen", "state": "start"})
        enc = Encoder(16000, 1, ds.FRAME_SAMPLES)
        try:
            for _ in range(4):
                board.binary(enc.encode(silence_pcm(1)))
            for _ in range(8):
                board.binary(enc.encode(speech_pcm(1)))
            for _ in range(22):          # 1.3 s of quiet ends the utterance
                board.binary(enc.encode(silence_pcm(1)))
        finally:
            enc.close()

        seen = {"stt": None, "start": False, "sentence": None, "stop": False, "audio": 0}
        deadline = time.time() + 90
        while time.time() < deadline:
            opcode, payload = board.read(timeout=90)
            if opcode == 0x2:
                seen["audio"] += 1
                continue
            if opcode != 0x1:
                continue
            msg = json.loads(payload.decode())
            kind = msg.get("type")
            if kind == "stt":
                seen["stt"] = msg.get("text")
            elif kind == "tts":
                state = msg.get("state")
                if state == "start":
                    seen["start"] = True
                elif state == "sentence_start":
                    seen["sentence"] = msg.get("text")
                elif state == "stop":
                    seen["stop"] = True
            if seen["start"] and seen["stop"] and seen["audio"]:
                break

        check("the transcript came back", seen["stt"], "what is on my calendar")
        check_true("tts started", seen["start"])
        check_true("opus frames came back", seen["audio"] > 0, "%d frames" % seen["audio"])
        check_true("the spoken text came back", seen["sentence"], seen["sentence"] or "")
        check_true("tts stopped", seen["stop"])
        check_true("the reply is shortened for the board",
                   len(seen["sentence"] or "") <= 280)

        print("--- push a line to the board ---")
        sent = http_json(base + "/say", {"text": "Dinner is ready."}, "POST")
        check("say reached one board", sent.get("boards"), 1)
        # Drain what was pushed so the socket is not left full.
        pushed = 0
        board.sock.settimeout(30)
        try:
            while pushed < 200:
                opcode, _payload = board.read(timeout=30)
                pushed += 1
                if opcode == 0x1 and json.loads(_payload.decode()).get("state") == "stop":
                    break
        except Exception:
            pass
        check_true("the pushed line produced audio", pushed > 0, "%d frames" % pushed)
        board.close()

        print("--- the status reflects the disconnect ---")
        time.sleep(1.0)
        st2 = http_json(base + "/status")
        check("no boards after the socket closed", st2.get("boards"), 0)
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except Exception:
            proc.kill()
        shutil.rmtree(data, ignore_errors=True)

    return finish()


def finish():
    print("")
    if FAILS:
        print("FAILURES: %d (%s)" % (len(FAILS), ", ".join(FAILS)))
        return 1
    print("ALL XIAOZHI CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
