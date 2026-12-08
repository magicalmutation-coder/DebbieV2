"""The xiaozhi device side: HTTP + WebSocket on one port, Opus in both directions.

The board fetches its configuration at boot and then streams audio over the same
listener, so this is a small HTTP server that upgrades to a WebSocket and nothing
else. It is written against the socket rather than a framework because the
container has no WebSocket library and the protocol needs so little of one: a
handshake, then unfragmented text and binary frames, both of which fit in the
same 60 ms audio frame.

Protocol (from the vendored firmware, main/protocols/websocket_protocol.cc):

    board -> server  {"type":"hello","transport":"websocket",
                      "audio_params":{"format":"opus","sample_rate":16000,
                                      "channels":1,"frame_duration":60}}
    server -> board  {"type":"hello","transport":"websocket","session_id":...,
                      "audio_params":{"format":"opus","sample_rate":24000,...}}
    board -> server  {"type":"listen","state":"start"|"stop"}
    board -> server  binary Opus packets, 16 kHz mono, 60 ms
    server -> board  {"type":"stt","text":"what it heard"}
    server -> board  {"type":"tts","state":"start"} + binary frames
                     + {"type":"tts","state":"sentence_start","text":...}
                     + {"type":"tts","state":"stop"}

The reply is deliberately short: the device renders plain text on a small screen
and cannot finish a chat-length answer, so markdown and emoji are stripped and
the first three sentences are kept.
"""

import base64
import hashlib
import json
import socket
import struct
import threading
import time
import urllib.parse
import uuid
import wave

RATE = 16000                 # what the board's microphone sends
OUT_RATE = 24000             # what the device's output codec expects
FRAME_SAMPLES = 960          # 60 ms at 16 kHz, one inbound packet
OUT_FRAME_SAMPLES = 1440     # 60 ms at 24 kHz, one outbound packet
VOICE_RMS = 2500             # measured room noise sat around 1000-4000
ENDPOINT_SILENCE_MS = 1200
MAX_UTTERANCE_SECONDS = 15
VOICE_MAX_SENTENCES = 3
VOICE_MAX_CHARS = 280
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

OPCODE_CONT, OPCODE_TEXT, OPCODE_BINARY = 0x0, 0x1, 0x2
OPCODE_CLOSE, OPCODE_PING, OPCODE_PONG = 0x8, 0x9, 0xA


# ----------------------------------------------------------------- small helpers
def pcm_rms(pcm):
    """Root-mean-square of PCM16 little-endian mono, the only VAD the board needs."""
    n = len(pcm) // 2
    if n <= 0:
        return 0
    total = 0
    for i in range(0, n * 2, 2):
        s = struct.unpack_from("<h", pcm, i)[0]
        total += s * s
    return int((total / n) ** 0.5)


def clean_spoken_text(text):
    """Strip what a 240x240 screen cannot show and a 15 s reply cannot finish."""
    s = str(text or "")
    if not s.strip():
        return ""
    import re

    s = re.sub(r"```[\s\S]*?```", " ", s)
    s = re.sub(r"`([^`]*)`", r"\1", s)
    s = re.sub(r"\*\*([^*]+)\*\*", r"\1", s)
    s = re.sub(r"\*([^*]+)\*", r"\1", s)
    s = re.sub(r"_([^_]+)_", r"\1", s)
    s = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", s)
    s = re.sub(r"^#{1,6}\s*", "", s, flags=re.M)
    s = re.sub(r"^\s*[-*+]\s+", "", s, flags=re.M)
    s = re.sub(r"^\s*\d+[.)]\s+", "", s, flags=re.M)
    s = re.sub(r"[*_#>|]", " ", s)
    s = re.sub(r"[\U0001F000-\U0001FAFF\u2600-\u27BF\u2B00-\u2BFF\u2190-\u21FF\uFE0F\u200D]", "", s)
    return re.sub(r"[ \t]+", " ", s).replace("\n\n", "\n").strip()


def to_spoken_reply(text):
    s = clean_spoken_text(text)
    if not s:
        return ""
    import re

    sentences = [x.strip() for x in re.findall(r"[^.!?]+[.!?]*", s) if x.strip()]
    if len(sentences) > VOICE_MAX_SENTENCES:
        s = " ".join(sentences[:VOICE_MAX_SENTENCES]).strip()
    if len(s) > VOICE_MAX_CHARS:
        s = s[:VOICE_MAX_CHARS].rsplit(" ", 1)[0] + "."
    return s.strip()


def read_exact(sock, n):
    chunks = []
    got = 0
    while got < n:
        piece = sock.recv(n - got)
        if not piece:
            raise ConnectionError("socket closed")
        chunks.append(piece)
        got += len(piece)
    return b"".join(chunks)


def read_frame(sock):
    """Return (opcode, payload) for one client frame. Client frames are masked."""
    b1, b2 = read_exact(sock, 2)
    opcode = b1 & 0x0F
    masked = bool(b2 & 0x80)
    length = b2 & 0x7F
    if length == 126:
        length = struct.unpack(">H", read_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack(">Q", read_exact(sock, 8))[0]
    mask = read_exact(sock, 4) if masked else b"\x00\x00\x00\x00"
    payload = read_exact(sock, length) if length else b""
    if masked and payload:
        payload = bytes(payload[i] ^ mask[i % 4] for i in range(len(payload)))
    return opcode, payload


def send_frame(sock, opcode, payload=b"", lock=None):
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header += struct.pack(">H", n)
    else:
        header.append(127)
        header += struct.pack(">Q", n)
    body = bytes(header) + payload
    if lock:
        with lock:
            sock.sendall(body)
    else:
        sock.sendall(body)


def send_json(sock, obj, lock=None):
    send_frame(sock, OPCODE_TEXT, json.dumps(obj).encode("utf-8"), lock)


# ------------------------------------------------------------------ the server
class Board:
    """One connected device. Sessions are kept so the agent can push a message."""

    def __init__(self, conn, addr, server):
        self.conn = conn
        self.addr = addr
        self.server = server
        self.session_id = uuid.uuid4().hex[:12]
        self.lock = threading.Lock()
        self.speaking = False
        self.silent_frames = 0
        self.buffer = bytearray()
        self.closed = False
        self.started = time.time()
        self.turns = 0
        self.last_text = ""

    # -- sending ---------------------------------------------------------
    def say(self, obj):
        send_json(self.conn, obj, self.lock)

    def audio(self, packet):
        send_frame(self.conn, OPCODE_BINARY, packet, self.lock)

    def close(self):
        self.closed = True
        try:
            send_frame(self.conn, OPCODE_CLOSE, b"", self.lock)
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass

    # -- the turn --------------------------------------------------------
    def finish_utterance(self):
        pcm = bytes(self.buffer)
        self.buffer = bytearray()
        self.speaking = False
        self.silent_frames = 0
        if len(pcm) < RATE:          # under half a second is a cough, not a question
            return
        self.server.handle_turn(self, pcm)

    # -- the read loop ---------------------------------------------------
    def run(self):
        try:
            while not self.closed:
                opcode, payload = read_frame(self.conn)
                if opcode == OPCODE_CLOSE:
                    break
                if opcode == OPCODE_PING:
                    send_frame(self.conn, OPCODE_PONG, payload, self.lock)
                    continue
                if opcode == OPCODE_BINARY:
                    self.on_audio(payload)
                    continue
                if opcode == OPCODE_TEXT:
                    try:
                        msg = json.loads(payload.decode("utf-8"))
                    except Exception:
                        continue
                    self.on_json(msg)
        except (ConnectionError, OSError, struct.error):
            pass
        finally:
            self.closed = True
            self.server.forget(self)
            try:
                self.conn.close()
            except Exception:
                pass

    def on_json(self, msg):
        kind = str(msg.get("type") or "")
        if kind == "hello":
            params = msg.get("audio_params") or {}
            # The reply's sample_rate is the OUTPUT rate: the device encodes what
            # it plays at that rate and does no resampling of its own.
            self.say({
                "type": "hello",
                "transport": "websocket",
                "session_id": self.session_id,
                "audio_params": {
                    "format": "opus",
                    "sample_rate": OUT_RATE,
                    "channels": 1,
                    "frame_duration": 60,
                },
            })
            self.server.note("hello from %s:%s (in %s Hz)" % (
                self.addr[0], self.addr[1], params.get("sample_rate", "?")))
            return
        if kind == "listen":
            state = str(msg.get("state") or "")
            if state == "start":
                self.buffer = bytearray()
                self.speaking = False
                self.silent_frames = 0
            elif state == "stop":
                if self.buffer:
                    self.finish_utterance()
            return
        if kind in ("abort",):
            self.buffer = bytearray()
            self.speaking = False
            self.silent_frames = 0
            return
        # Anything else the firmware sends (device info, mcp, iot) is ignored: this
        # endpoint is voice only, and saying nothing is better than an error frame.

    def on_audio(self, packet):
        try:
            pcm = self.server.decoder.decode(packet, FRAME_SAMPLES)
        except Exception as exc:
            self.server.note("decode failed: %s" % exc)
            return
        rms = pcm_rms(pcm)
        if rms >= VOICE_RMS:
            self.speaking = True
            self.silent_frames = 0
        elif self.speaking:
            # Count silence as audio time, not wall-clock time: a frame is 60 ms
            # whether it arrived over Wi-Fi in one burst or in real time, and the
            # threshold then means the same thing to a test as to a board.
            self.silent_frames += 1
            if self.silent_frames * 60 >= ENDPOINT_SILENCE_MS:
                self.finish_utterance()
                return
        if self.speaking or rms >= VOICE_RMS:
            limit = RATE * 2 * MAX_UTTERANCE_SECONDS
            if len(self.buffer) < limit:
                self.buffer.extend(pcm)
            if len(self.buffer) >= limit:
                self.finish_utterance()


class DeviceServer:
    """The listener. Start it, hand it three callables, forget about it."""

    def __init__(self, port, stt, agent, tts, key="", log=None, host="0.0.0.0"):
        self.port = int(port)
        self.host = host
        self.stt = stt
        self.agent = agent
        self.tts = tts
        # A board cannot sign in, so the one credential it can carry is a key in
        # the URL it was configured with. Empty means "no key required", which is
        # only sensible on a machine you would leave the front door open on.
        self.key = str(key or "")
        self.log = log or (lambda msg: None)
        self._sock = None
        self._thread = None
        self._stop = threading.Event()
        self.boards = set()
        self.started_at = 0.0
        self.error = ""
        self.last_event = ""
        from libopus import Decoder  # local import so the module loads without libopus

        self.decoder = Decoder(RATE, 1)

    # -- lifecycle -------------------------------------------------------
    def start(self):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind((self.host, self.port))
        except OSError as exc:
            self.error = "cannot bind %s:%s (%s)" % (self.host, self.port, exc)
            raise
        s.listen(8)
        s.settimeout(0.5)
        self._sock = s
        self.started_at = time.time()
        self._thread = threading.Thread(target=self._accept_loop, name="xiaozhi", daemon=True)
        self._thread.start()
        self.log("listening on %s:%s" % (self.host, self.port))

    def stop(self):
        self._stop.set()
        for b in list(self.boards):
            b.close()
        if self._sock:
            try:
                self._sock.close()
            except Exception:
                pass
        self._sock = None

    @property
    def running(self):
        return bool(self._sock) and not self._stop.is_set()

    def _accept_loop(self):
        while not self._stop.is_set():
            try:
                conn, addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._serve, args=(conn, addr), daemon=True).start()

    # -- one connection --------------------------------------------------
    def _serve(self, conn, addr):
        try:
            request = self._read_request(conn)
        except (ConnectionError, OSError):
            conn.close()
            return
        if request is None:
            conn.close()
            return
        method, path, headers = request
        base_path, _, query = path.partition("?")
        given = ""
        try:
            given = (urllib.parse.parse_qs(query).get("key") or [""])[0]
        except Exception:
            given = ""
        if self.key and given != self.key:
            body = json.dumps({"ok": False, "error": "a device key is required"}).encode()
            conn.sendall(
                b"HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\n"
                b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body
            )
            self.note("rejected %s from %s:%s (no device key)" % (base_path, addr[0], addr[1]))
            conn.close()
            return
        if method == "GET" and base_path.startswith("/xiaozhi/ota"):
            self._answer_ota(conn, headers)
            conn.close()
            return
        if headers.get("upgrade", "").lower() != "websocket":
            body = json.dumps({"ok": False, "error": "websocket upgrade required"}).encode()
            conn.sendall(
                b"HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n"
                b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body
            )
            conn.close()
            return
        key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(
            hashlib.sha1((key + WS_GUID).encode()).digest()
        ).decode()
        conn.sendall(
            (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                "Sec-WebSocket-Accept: %s\r\n\r\n" % accept
            ).encode()
        )
        board = Board(conn, addr, self)
        self.boards.add(board)
        self.note("board connected from %s:%s" % addr)
        board.run()

    def _read_request(self, conn):
        data = b""
        while b"\r\n\r\n" not in data:
            piece = conn.recv(4096)
            if not piece:
                return None
            data += piece
            if len(data) > 16384:
                return None
        head, _, _rest = data.partition(b"\r\n\r\n")
        lines = head.decode("latin-1").split("\r\n")
        if not lines:
            return None
        parts = lines[0].split()
        if len(parts) < 2:
            return None
        method, path = parts[0], parts[1]
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        return method, path, headers

    def _answer_ota(self, conn, headers):
        host = headers.get("host") or ("127.0.0.1:%d" % self.port)
        secure = headers.get("x-forwarded-proto", "").lower() == "https"
        url = ("wss://" if secure else "ws://") + host + "/xiaozhi/v1/"
        if self.key:
            url += "?key=" + urllib.parse.quote(self.key)
        body = json.dumps({
            "type": "ota",
            "websocket": {"url": url},
            "firmware": {"version": "0.0.0", "url": ""},
            "activation": {"code": "", "message": "", "challenge": ""},
            "server_time": {
                "timestamp": int(time.time() * 1000),
                "timezone_offset": 0,
            },
        }).encode()
        conn.sendall(
            b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body
        )
        self.note("OTA config served to %s" % headers.get("host", "?"))

    # -- shared state ----------------------------------------------------
    def note(self, msg):
        self.last_event = msg
        self.log(msg)

    def forget(self, board):
        self.boards.discard(board)
        self.note("board %s disconnected" % board.session_id)

    def handle_turn(self, board, pcm):
        """Speech in, speech out. One turn at a time per board."""
        board.turns += 1
        try:
            text = self.stt(pcm)
        except Exception as exc:
            self.note("stt failed: %s" % exc)
            board.say({"type": "tts", "state": "stop"})
            return
        text = (text or "").strip()
        if not text:
            board.say({"type": "tts", "state": "stop"})
            return
        board.last_text = text
        board.say({"type": "stt", "text": text})
        self.note("heard: %s" % text)
        try:
            reply = self.agent(text)
        except Exception as exc:
            self.note("agent failed: %s" % exc)
            reply = "I could not ask the agent just now."
        spoken = to_spoken_reply(reply)
        if not spoken:
            spoken = "I do not have an answer for that."
        try:
            pcm_out = self.tts(spoken)
        except Exception as exc:
            self.note("tts failed: %s" % exc)
            board.say({"type": "tts", "state": "stop"})
            return
        board.say({"type": "tts", "state": "start", "session_id": board.session_id})
        from libopus import Encoder

        enc = Encoder(OUT_RATE, 1, OUT_FRAME_SAMPLES)
        try:
            step = OUT_FRAME_SAMPLES * 2
            for i in range(0, len(pcm_out), step):
                chunk = pcm_out[i:i + step]
                if len(chunk) < step:
                    chunk = chunk + b"\x00" * (step - len(chunk))
                board.audio(enc.encode(chunk))
        finally:
            enc.close()
        board.say({"type": "tts", "state": "sentence_start", "text": spoken})
        board.say({"type": "tts", "state": "stop"})
        self.note("spoken (%d chars): %s" % (len(spoken), spoken[:80]))

    def say(self, text):
        """Push a line to every connected board (used by the xiaozhi_say tool)."""
        spoken = to_spoken_reply(text)
        if not spoken or not self.boards:
            return 0
        pcm_out = self.tts(spoken)
        from libopus import Encoder

        enc = Encoder(OUT_RATE, 1, OUT_FRAME_SAMPLES)
        sent = 0
        try:
            for board in list(self.boards):
                board.say({"type": "tts", "state": "start", "session_id": board.session_id})
                step = OUT_FRAME_SAMPLES * 2
                for i in range(0, len(pcm_out), step):
                    chunk = pcm_out[i:i + step]
                    if len(chunk) < step:
                        chunk = chunk + b"\x00" * (step - len(chunk))
                    board.audio(enc.encode(chunk))
                board.say({"type": "tts", "state": "sentence_start", "text": spoken})
                board.say({"type": "tts", "state": "stop"})
                sent += 1
        finally:
            enc.close()
        return sent


def wav_to_pcm16(path):
    """Read a WAV and return (pcm16 mono bytes, rate)."""
    with wave.open(path, "rb") as w:
        rate = w.getframerate()
        channels = w.getnchannels()
        width = w.getsampwidth()
        frames = w.readframes(w.getnframes())
    if width != 2:
        raise ValueError("expected 16-bit audio, got %d-byte samples" % width)
    if channels == 2:
        frames = _left_channel(frames)
    return frames, rate


def _left_channel(stereo):
    """Left channel of interleaved PCM16 stereo, which is what we need for mono."""
    out = bytearray()
    for i in range(0, len(stereo) - 3, 4):
        out += stereo[i:i + 2]
    return bytes(out)
