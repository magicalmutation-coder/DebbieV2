"""Transcribe one WAV with faster-whisper, for the xiaozhi voice path.

Runs under the Piper venv's interpreter because that is where faster-whisper is
installed (or will be). Kept as a separate process on purpose: a model load costs
seconds and must not block the app's own routes, and a crash here cannot take the
device listener down with it.

    whisper_stt.py <wav> [model] [models_dir]

Prints the transcript on stdout. Exit 3 means faster-whisper is not installed,
which the app reports as "speech recognition is not installed" rather than as a
failed turn.
"""

import os
import sys
import wave

RATE = 16000


def load_audio(path):
    """Read a WAV as mono float32 at 16 kHz, the shape faster-whisper wants.

    Passing samples instead of a filename is deliberate: faster-whisper decodes a
    path with PyAV, and 1.2.1 calls `av.open(..., metadata_errors=...)`, which PyAV
    19 rejects - a voice turn would then fail with a TypeError from a library two
    layers down. An array never reaches that code. Anything not already 16 kHz mono
    is converted here with numpy, which the venv has anyway.
    """
    import numpy as np

    with wave.open(path, "rb") as w:
        rate = w.getframerate()
        channels = w.getnchannels()
        width = w.getsampwidth()
        raw = w.readframes(w.getnframes())
    if width != 2:
        raise ValueError("expected 16-bit audio, got %d-byte samples" % width)
    audio = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)
    if rate != RATE and len(audio):
        n = max(1, int(round(len(audio) * RATE / float(rate))))
        audio = np.interp(
            np.linspace(0.0, len(audio) - 1, n), np.arange(len(audio), dtype=np.float32), audio
        ).astype(np.float32)
    return audio


def main():
    if len(sys.argv) < 2:
        print("usage: whisper_stt.py <wav> [model] [models_dir]", file=sys.stderr)
        return 2
    wav = sys.argv[1]
    model_name = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else "base.en"
    models_dir = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else ""

    try:
        from faster_whisper import WhisperModel
    except Exception as exc:  # noqa: BLE001 - the message is the point
        print("faster-whisper is not installed: %s" % exc, file=sys.stderr)
        return 3

    # A model baked as a folder (…/base.en/model.bin) is used directly; otherwise
    # the name is left to faster-whisper, which downloads into models_dir. Both
    # layouts exist in the wild and an image should not have to match one guess.
    model_ref = model_name
    download_root = models_dir or None
    if models_dir:
        candidate = os.path.join(models_dir, model_name)
        if os.path.isdir(candidate):
            model_ref = candidate
            download_root = None

    try:
        model = WhisperModel(
            model_ref,
            device="cpu",
            compute_type="int8",
            download_root=download_root,
        )
        segments, _info = model.transcribe(
            # No vad_filter: the device path has already decided where speech
            # starts and ends (RMS + 20 silent frames), and faster-whisper's VAD
            # downloads a second model on first use - a network call in the middle
            # of a voice turn. Samples, not a path, so PyAV is never reached.
            load_audio(wav), language="en", vad_filter=False, beam_size=1,
        )
        text = " ".join((s.text or "").strip() for s in segments).strip()
    except Exception as exc:  # noqa: BLE001
        print("whisper failed: %s" % exc, file=sys.stderr)
        return 4

    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
