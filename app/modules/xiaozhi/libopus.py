"""Minimal libopus bindings, enough for a voice device.

The xiaozhi board speaks Opus in both directions (16 kHz in, 24 kHz out), and the
container already has libopus because ffmpeg links it. Binding it directly with
ctypes means this module needs no pip install and no venv: the app runs on the
system python and still encodes and decodes.

Only the four calls the device path needs are wrapped - create/destroy for the
encoder and decoder, and encode/decode one frame at a time. Everything else
(Opus application, frame sizes, error strings) is a constant here.
"""

import ctypes
import ctypes.util

OPUS_APPLICATION_VOIP = 2048
OPUS_OK = 0
MAX_PACKET = 4000

_lib = None


def load():
    """Return the process-wide libopus handle, or raise with a message that says
    what to install rather than a bare OSError."""
    global _lib
    if _lib is not None:
        return _lib
    candidates = ["libopus.so.0", "libopus.so", "libopus.dylib", "opus.dll"]
    found = ctypes.util.find_library("opus")
    if found:
        candidates.insert(0, found)
    last = None
    for name in candidates:
        if not name:
            continue
        try:
            lib = ctypes.CDLL(name)
            break
        except OSError as exc:  # try the next spelling
            last = exc
    else:
        raise RuntimeError(
            "libopus is not installed (tried %s): %s"
            % (", ".join(c for c in candidates if c), last)
        )

    lib.opus_encoder_create.restype = ctypes.c_void_p
    lib.opus_encoder_create.argtypes = [
        ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)
    ]
    lib.opus_encode.restype = ctypes.c_int
    lib.opus_encode.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(ctypes.c_int16), ctypes.c_int,
        ctypes.POINTER(ctypes.c_ubyte), ctypes.c_int,
    ]
    lib.opus_encoder_destroy.restype = None
    lib.opus_encoder_destroy.argtypes = [ctypes.c_void_p]

    lib.opus_decoder_create.restype = ctypes.c_void_p
    lib.opus_decoder_create.argtypes = [
        ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)
    ]
    lib.opus_decode.restype = ctypes.c_int
    lib.opus_decode.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(ctypes.c_ubyte), ctypes.c_int,
        ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int,
    ]
    lib.opus_decoder_destroy.restype = None
    lib.opus_decoder_destroy.argtypes = [ctypes.c_void_p]

    _lib = lib
    return lib


def _check(ok, what):
    if ok != OPUS_OK:
        raise RuntimeError("%s failed (libopus error %d)" % (what, ok))


class Encoder:
    def __init__(self, rate, channels=1, frame_size=None):
        lib = load()
        self.rate = int(rate)
        self.channels = int(channels)
        err = ctypes.c_int(0)
        self._handle = lib.opus_encoder_create(
            self.rate, self.channels, OPUS_APPLICATION_VOIP, ctypes.byref(err)
        )
        _check(err.value, "opus_encoder_create")
        # 60 ms is what the device uses; the caller passes the real frame size.
        self.frame_size = int(frame_size or (self.rate * 60 // 1000))

    def encode(self, pcm):
        """PCM16 little-endian mono -> one Opus packet (bytes)."""
        lib = load()
        samples = len(pcm) // 2
        buf = (ctypes.c_int16 * samples).from_buffer_copy(pcm)
        out = (ctypes.c_ubyte * MAX_PACKET)()
        n = lib.opus_encode(self._handle, buf, samples, out, MAX_PACKET)
        if n < 0:
            raise RuntimeError("opus_encode failed (%d)" % n)
        return bytes(bytearray(out[:n]))

    def close(self):
        if self._handle:
            load().opus_encoder_destroy(self._handle)
            self._handle = None

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


class Decoder:
    def __init__(self, rate, channels=1):
        lib = load()
        self.rate = int(rate)
        self.channels = int(channels)
        err = ctypes.c_int(0)
        self._handle = lib.opus_decoder_create(
            self.rate, self.channels, ctypes.byref(err)
        )
        _check(err.value, "opus_decoder_create")

    def decode(self, packet, frame_size=None):
        """One Opus packet -> PCM16 little-endian mono (bytes).

        frame_size is the maximum decoded samples; a 60 ms frame at 16 kHz is 960.
        """
        lib = load()
        samples = int(frame_size or (self.rate * 60 // 1000))
        data = (ctypes.c_ubyte * len(packet)).from_buffer_copy(packet)
        out = (ctypes.c_int16 * samples)()
        n = lib.opus_decode(self._handle, data, len(packet), out, samples, 0)
        if n < 0:
            raise RuntimeError("opus_decode failed (%d)" % n)
        return ctypes.string_at(ctypes.addressof(out), n * 2)

    def close(self):
        if self._handle:
            load().opus_decoder_destroy(self._handle)
            self._handle = None

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
