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

import sys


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
            wav, language="en", vad_filter=True, beam_size=1,
        )
        text = " ".join((s.text or "").strip() for s in segments).strip()
    except Exception as exc:  # noqa: BLE001
        print("whisper failed: %s" % exc, file=sys.stderr)
        return 4

    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
