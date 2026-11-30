import json
import time
import threading
import logging
from pathlib import Path
from typing import Any, Dict, Optional

logger = logging.getLogger(__name__)


class TokenCounter:
    """Process-wide counter for LLM token usage.

    Counts whatever the backend reports (`usage` in an OpenAI-compatible
    response) and falls back to a character-based estimate when absent.
    Persisted so it survives a restart and stays readable by the API.
    """

    _lock = threading.Lock()
    _data: Optional[Dict[str, Any]] = None
    _path: Optional[Path] = None

    def __init__(self, data_dir=None):
        if data_dir is not None:
            TokenCounter._path = Path(data_dir) / "token_usage.json"

    @classmethod
    def _load(cls) -> Dict[str, Any]:
        if cls._data is not None:
            return cls._data
        data = {"prompt": 0, "completion": 0, "total": 0, "calls": 0,
                "started": time.time(), "last_call": 0, "by_provider": {}}
        if cls._path and cls._path.exists():
            try:
                data.update(json.loads(cls._path.read_text(encoding="utf-8")))
            except Exception:
                pass
        cls._data = data
        return data

    @classmethod
    def _save(cls):
        if not cls._path:
            return
        try:
            cls._path.parent.mkdir(parents=True, exist_ok=True)
            cls._path.write_text(json.dumps(cls._data, indent=2), encoding="utf-8")
        except Exception as e:
            logger.warning(f"Token usage save failed: {e}")

    @classmethod
    def record(cls, prompt_text: str, completion_text: str,
               usage: Optional[Dict[str, Any]] = None,
               provider: str = "", model: str = "") -> Dict[str, Any]:
        with cls._lock:
            data = cls._load()

            if usage and isinstance(usage, dict):
                p = int(usage.get("prompt_tokens") or 0)
                c = int(usage.get("completion_tokens") or 0)
                t = int(usage.get("total_tokens") or (p + c))
            else:
                # ~4 chars per token is a reasonable offline estimate
                p = max(1, len(prompt_text or "") // 4)
                c = max(1, len(completion_text or "") // 4)
                t = p + c

            data["prompt"] += p
            data["completion"] += c
            data["total"] += t
            data["calls"] += 1
            data["last_call"] = time.time()

            key = provider or "unknown"
            bp = data.setdefault("by_provider", {}).setdefault(key, {"prompt": 0, "completion": 0, "total": 0, "calls": 0})
            bp["prompt"] += p
            bp["completion"] += c
            bp["total"] += t
            bp["calls"] += 1

            cls._save()
            return {"prompt": p, "completion": c, "total": t}

    @classmethod
    def snapshot(cls) -> Dict[str, Any]:
        with cls._lock:
            data = dict(cls._load())
        data.pop("by_provider", None)
        return data

    @classmethod
    def detail(cls) -> Dict[str, Any]:
        with cls._lock:
            return dict(cls._load())

    @classmethod
    def reset(cls):
        with cls._lock:
            cls._data = {"prompt": 0, "completion": 0, "total": 0, "calls": 0,
                         "started": time.time(), "last_call": 0, "by_provider": {}}
            cls._save()
