import json
import time
import threading
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


class AuditLog:
    """Append-only evidence trail of every action taken against a target.

    One JSONL file per day under <data_dir>/audit/. This is the record used to
    justify findings in a report and to prove scope compliance.
    """

    def __init__(self, data_dir):
        self.dir = Path(data_dir) / "audit"
        self._lock = threading.Lock()

    def _path(self) -> Path:
        day = time.strftime("%Y-%m-%d")
        return self.dir / f"audit-{day}.jsonl"

    def record(self, actor: str, action: str, target: str = "", **fields) -> Dict[str, Any]:
        entry = {
            "ts": time.time(),
            "iso": time.strftime("%Y-%m-%dT%H:%M:%S"),
            "actor": actor,
            "action": action,
            "target": target,
            **fields,
        }
        try:
            with self._lock:
                self.dir.mkdir(parents=True, exist_ok=True)
                with open(self._path(), "a", encoding="utf-8") as f:
                    f.write(json.dumps(entry) + "\n")
        except Exception as e:
            logger.error(f"Audit write failed: {e}")
        return entry

    def read(self, limit: int = 500, day: Optional[str] = None) -> List[Dict[str, Any]]:
        if day:
            path = self.dir / f"audit-{day}.jsonl"
            paths = [path] if path.exists() else []
        else:
            paths = sorted(self.dir.glob("audit-*.jsonl")) if self.dir.exists() else []

        entries: List[Dict[str, Any]] = []
        for p in paths:
            try:
                for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
                    line = line.strip()
                    if line:
                        try:
                            entries.append(json.loads(line))
                        except Exception:
                            continue
            except Exception:
                continue
        return entries[-limit:]

    def status(self) -> Dict[str, Any]:
        files = sorted(self.dir.glob("audit-*.jsonl")) if self.dir.exists() else []
        total = 0
        for p in files:
            try:
                total += sum(1 for _ in p.open("r", encoding="utf-8", errors="replace"))
            except Exception:
                pass
        return {"files": len(files), "entries": total, "dir": str(self.dir)}
