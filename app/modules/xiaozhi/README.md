# Xiaozhi voice

An xiaozhi-esp32 board fetches its configuration at boot, then streams Opus audio
over a WebSocket. This app is the other end of that socket: it hears the speech
(STT), asks the agent, and speaks the answer back (Piper).

It replaces DebbieBot v1's `server-modules/xiaozhi.js`, which did the same job in
Node against a chat endpoint. The protocol is unchanged - it is the one the
vendored firmware speaks (`main/protocols/websocket_protocol.cc`) - but a turn is
now an **agent job**, so the board reaches the agent and its tools rather than a
bare chat completion. Which of those tools it may actually use is the policy note
below.

## The two URLs

| URL | What it is |
|---|---|
| `GET /xiaozhi/ota/?key=<device-key>` | the boot config: `{"websocket":{"url":"ws://<host>:13400/xiaozhi/v1/?key=..."}}`. The board stores the URL in NVS, so pointing it here needs no reflash. |
| `WS /xiaozhi/v1/?key=<device-key>` | the audio. `hello`, `listen start/stop`, binary Opus frames in, `stt` / `tts` messages and Opus frames out. |

Both are on **one port, 13400**, because that is what a board is configured with.
The port is published by the container (`13400:13400`).

## The device key

A board cannot sign in, so the one credential it can carry is a key in the URL.
Both the OTA fetch and the socket require it, and a request without it is
refused with **401** - the port is not an open door just because there is no
login.

The key comes from `XIAOZHI_KEY` (or `XIAOZHI_TOKEN`), else from
**`/data/xiaozhi.json`**, generated once on first start and reused, so a reboot
does not invalidate the URL already stored in the board's NVS. It is shown on
`GET /status` (behind the dashboard's auth) and in the pane, with a copy button,
so configuring a board is paste-once.

No TLS on 13400: this is a home-LAN board. If it ever needs to leave the LAN,
put Caddy in front with `wss://` and the same key.

## A turn

1. The board sends 60 ms Opus frames at 16 kHz mono. They are decoded with
   libopus (already in the image because ffmpeg links it), and the RMS decides
   whether there is speech.
2. Silence is counted **in audio time** - 20 frames of 60 ms - not wall-clock
   time. A frame means the same 60 ms whether it arrived in real time or in a
   burst, which is also what makes the pipeline testable without a board.
3. The utterance is transcribed by `faster-whisper` (in the Piper venv, if it is
   installed), the text is sent to the board as `{"type":"stt"}`, and the agent is
   asked with `POST /api/agent/jobs`.
4. The reply is shortened for the device (markdown and emoji stripped, first
   three sentences, 280 characters), spoken by Piper, resampled to 24 kHz by
   ffmpeg, encoded to Opus and sent back between `tts start` and `tts stop`.

## What is and is not installed

| Piece | Where it comes from | If it is missing |
|---|---|---|
| libopus | the image (ffmpeg dependency) | the app reports why at start |
| Piper + voices | `/app/.venv-piper`, `/data/media/piper-voices` | `tts: false`, `/say` refuses |
| faster-whisper | **must be added to the image** | `stt: false`; a turn answers "speech recognition is not installed" |

Nothing here fakes a missing piece. `GET /api/modules/xiaozhi/status` is the
authority, and the pane shows the same three badges.

To add the model:

```bash
/app/.venv-piper/bin/pip install faster-whisper
# the model downloads on first use into /data/media/whisper-models
```

The app picks it up within a minute (the availability check is cached that long),
with no restart.

## Settings

`voice` is stored in the app's own `state.json` (papy data folder, on the volume).
It defaults to the first installed voice. The pane lists them; `POST /config`
changes it.

## Tools

| Tool | Policy | What it does |
|---|---|---|
| `xiaozhi_status` | allow | listener state, connected boards, which pieces are installed, last event |
| `xiaozhi_say` | **ask** | speak a sentence on every connected board |

## What a voice turn may do

A turn is an agent job started with **`autoApprove: true`** — the operator's
decision on 2026-12-09, made once for this device. Every MCP tool is `ask`, and
the dispatcher's gate auto-approves `ask` in an auto-approve run, so the board can
call any connected server: context7, playwright, github (including writes),
firecrawl. `allow`-policy tools work as before.

That is the same choice the dashboard's YOLO toggle makes, and it is worth saying
plainly rather than implying the board is limited: **a voice turn can act.** The
boundary is the MCP configuration and the `deny` overrides on the Tools page, not
the approval bar. If that is ever too broad, the narrow shape is a per-request
allow-list (the job already carries `tools`): send `autoApprove: false` plus an
explicit read-only set such as `mcp__context7__query-docs` and
`mcp__github__search_*`, never a blanket flag. Reverting is one line in
`ask_agent()`.

## Tests

`test_xiaozhi.py` runs the real app and acts as a board: handshake, hello, Opus
frames for a tone, then asserts the transcript, the `tts` sequence and the Opus
frames that come back - and pushes a line through `/say`. The brain is stubbed
(`XIAOZHI_TEST_BRAIN=1`) so no model is needed; Piper, ffmpeg and libopus are
real, because those are what an image usually gets wrong.

```bash
docker run --rm -v <local>/app/modules/xiaozhi:/pkg \
  -v debbiev2_debbiev2-state:/data:ro -w /pkg --entrypoint python3 \
  debbiev2:local test_xiaozhi.py
```

**Docker Desktop cannot mount a Windows mapped drive.** `-v Z:\...` fails (a
network drive is not a shareable path), and the container then starts with an empty
`/pkg` and reports that `test_xiaozhi.py` does not exist - which reads like a
broken module rather than a broken mount. Copy the folder to a local disk path, or
mount a checkout there, and the same command works. Mounting the volume `:ro` is
what lets the real Piper voices be found at `/data/media/piper-voices`.
