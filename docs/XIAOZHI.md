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
