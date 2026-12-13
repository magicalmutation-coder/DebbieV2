# Transcribe

Audio → text with Whisper, on the PC's GPU, behind the agent's own session.

The container cannot see the host GPU, so the heavy part runs as a small HTTP
service **on the host** (`host-service/whisper-serve.py`, port 8098), reached
from the container as `host.docker.internal:8098` — the same pattern as
Ollama. This module is the one authenticated door to it: the phone app and the
agent post audio here, never to the host service directly.

## Routes

```
POST /api/modules/transcribe/run     {"audio":"<base64>"}
                                   or {"path":"/data/.../audio.m4a"}
  -> {"ok":true,"text":"...","language":"en","duration":258.5,"took":6.7,
      "model":"small.en","segments":[{"start":0.0,"end":4.2,"text":"..."}]}

POST /api/modules/transcribe/chunk   {"upload":"<id>","part":0,"audio":"<base64>"}
  -> {"ok":true,"received":<bytes so far>}
POST /api/modules/transcribe/chunk   {"upload":"<id>","done":true}
  -> the same result object as /run (the file is removed afterwards)

GET  /api/modules/transcribe/health  -> {"ok":true,"upstream":{"model":...}}
```

Use `chunk` for anything long: an hour of AAC is ~32 MB, and a phone should
not have to build one 43 MB base64 string. Parts append in order and are
removed after `done`.

The body is JSON because core reads every POST body before feature dispatch;
a raw audio stream is already consumed by the time a module is asked. An hour
of AAC is tens of megabytes, so base64 is large but bounded, and this is a
LAN/tailnet upload, not a metered link.

## Host service

```
python -m venv .venv
.venv\Scripts\python -m pip install -r host-service/requirements.txt
# NVIDIA CUDA wheels provide cuBLAS/cuDNN; no system CUDA toolkit needed.
python host-service/whisper-serve.py        # WHISPER_MODEL=small.en by default
```

**Keep it running.** A console `python` dies with its window (and an agent
session's background shell has a timeout), which turns every transcription
into "the transcriber is not answering". Put a launcher in the per-user Startup
folder instead of a scheduled task - `schtasks /Create /SC ONLOGON` is refused
with "Access is denied" on a policy-managed account, while the Startup folder
needs no elevation:

1. `start-whisper.example.cmd` beside the service, with `%HERE%` pointing at the
   folder that holds `.venv` and `whisper-serve.py`.
2. Copy it to `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\`.
3. It launches `pythonw.exe` with the CUDA DLL directories on PATH, appending
   output to `serve.log`; start it once by hand to check /health.

- `key.txt` beside the service is a shared key; put the same value in
  `/data/transcribe-key` inside the agent. Without it, anyone on the LAN could
  make the GPU spin. The key is never returned in a response or logged.
- The service binds `0.0.0.0:8098` because containers cannot reach the host's
  loopback. Treat the port as LAN-only.
- `WHISPER_MODEL` and `WHISPER_COMPUTE` choose the model (`small.en`,
  `medium.en`, `large-v3-turbo`, ...) and precision (`int8_float16`).

## Measured here

RTX 5070 Ti Laptop, `small.en`, `int8_float16`, greedy + VAD, while Ollama held
its usual agent model resident:

| audio | transcribe | speed |
|---|---|---|
| 29 s | 1.5 s | ~19× realtime |
| 4.3 min | 6.9 s | ~37× realtime |

An hour of lecture is therefore about two minutes. `medium.en` and
`large-v3-turbo` fit in the remaining VRAM but contend harder with Ollama;
raise the model only with the GPU free.

Verified from the phone app too: a 4:18 recording uploaded in four 3 MB parts
and came back as 57 timestamped lines in the session document.
