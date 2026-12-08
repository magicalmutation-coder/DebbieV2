# Xiaozhi / ESP32 voice board

The app hosts one raw listener on **13400/tcp** for a Xiaozhi-compatible board:

- `GET /xiaozhi/ota/` — the JSON that repoints the board's NVS without reflashing.
- WebSocket upgrade at `/xiaozhi/v1/` — the audio protocol (hello, listen
  start/stop, Opus frames in, RMS VAD, STT, agent, Piper TTS, Opus back).

The board is on the LAN and cannot use a dashboard session, so there is **no
dashboard login on 13400**. Instead the module requires a **per-device key in the
URL**:

```
ws://<lan-ip>:13400/xiaozhi/v1/?key=<device-key>
```

The OTA JSON carries the same URL. The key is generated once into
`/data/xiaozhi.json` (or set explicitly with `XIAOZHI_TOKEN`) and is exposed only
on the dashboard's authenticated status route (`/api/modules/xiaozhi/status`).

`board_url` uses `PA_LAN_IP` from `.env`, so that variable must be **this**
host's LAN address (the machine running Docker), not the retired box's. It was
left at `192.168.122.146` after the stack moved and the pane offered a URL no
board could reach. On this PC it is `192.168.123.132`; give the host a DHCP
reservation or the address will change and the board's saved NVS URL will rot.

That `.env` on this machine is **read-only and hidden**, so an edit appears to
take and later reverts to the old address; the live value is therefore pinned in
`D:\debbiev2\docker-compose.override.yml` (`environment: PA_LAN_IP`), which wins
over `.env`. Change it there on this host.
**No TLS on 13400.** This is a home-LAN board, not an internet service. If it
ever needs to leave the LAN, put Caddy in front with `wss://` and a per-device
key — more moving parts, and the board must trust the certificate.

## Speech-to-text

`faster-whisper` **base.en** is baked at `/opt/whisper` (`WHISPER_MODEL_DIR`) in
the `debbiev2` image and runs on CPU from the same venv as Piper
(`/app/.venv-piper/bin/python`, which also has `opuslib` and `websockets`).

The model download is best-effort at build time: an offline build still produces
an image. When the model is absent the module reports `stt: false` and tells the
board "speech recognition is not installed" instead of going silent; the same
pipeline picks the model up when it lands, with no code change.

`av` is pinned **below 19** in the image. faster-whisper 1.2.1 calls
`av.open(..., metadata_errors="ignore")` when it decodes a *filename*, and PyAV
19 rejects that kwarg, so `transcribe("/tmp/x.wav")` fails with a `TypeError`
inside the library. `whisper_stt.py` avoids that path by passing float32 samples,
but the pin protects every other caller. `vad_filter` is off for the same class
of reason: it downloads a Silero model mid-turn, and on this image the hub client
and fsspec disagree.

## Shipping a fix to the module

`app/modules` is a symlink to `/data/modules`, and `scripts/modules-sync.py`
only replaces a module when the **image's version is higher** than the volume's.
So an edit to `app/modules/xiaozhi/*` in a new image reaches the running app
**only if `module.json`'s `version` is bumped**; equal versions keep the volume
copy (that is what protects a store install from being overwritten). The
`whisper_stt.py` PyAV fix was silently ignored once for exactly this reason —
bump to `1.0.1` and it upgraded.

The listener starts at boot because `enabledByDefault` is now `true`. Publishing
a device port was deliberate; a module that binds 13400 on a fresh install is
what the board needs.
