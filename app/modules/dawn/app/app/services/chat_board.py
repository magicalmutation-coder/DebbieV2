import json
import time
import threading
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


class ChatBoard:
    """Shared, persistent message board that swarm bots use to coordinate.

    Messages are append-only and monotonically numbered so any bot can cheaply
    poll for "what did the others say since I last looked".
    """

    def __init__(self, data_dir, campaign_id: str):
        self.campaign_id = campaign_id
        self.dir = Path(data_dir) / "swarm"
        self.path = self.dir / f"{campaign_id}.json"
        self._lock = threading.Lock()
        self._messages: List[Dict[str, Any]] = []
        self._next_id = 1
        self._load()

    def exists(self) -> bool:
        return self.path.exists() or bool(self._messages)

    # ---------- persistence ----------

    def _load(self):
        if self.path.exists():
            try:
                data = json.loads(self.path.read_text(encoding="utf-8"))
                self._messages = data.get("messages", [])
                self._next_id = (self._messages[-1]["id"] + 1) if self._messages else 1
            except Exception as e:
                logger.warning(f"Failed to load chat board {self.path}: {e}")

    def _save(self):
        try:
            self.dir.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps({"messages": self._messages}, indent=2), encoding="utf-8")
            tmp.replace(self.path)
        except Exception as e:
            logger.error(f"Failed to save chat board: {e}")

    # ---------- api ----------

    def post(self, bot_id: str, kind: str, text: str, data: Optional[Dict] = None) -> Dict[str, Any]:
        with self._lock:
            msg = {
                "id": self._next_id,
                "ts": time.time(),
                "bot_id": bot_id,
                "kind": kind,      # info | plan | attack | success | failure | intel | alert
                "text": text,
                "data": data or {},
            }
            self._next_id += 1
            self._messages.append(msg)
            if len(self._messages) > 2000:
                self._messages = self._messages[-1500:]
            self._save()
            return msg

    def messages_since(self, since_id: int) -> List[Dict[str, Any]]:
        with self._lock:
            return [m for m in self._messages if m["id"] > since_id]

    def all(self) -> List[Dict[str, Any]]:
        with self._lock:
            return list(self._messages)

    def last_id(self) -> int:
        with self._lock:
            return self._next_id - 1

    def intel(self, kinds=("intel", "success", "alert")) -> List[Dict[str, Any]]:
        """Return messages that carry useful intelligence for peers."""
        with self._lock:
            return [m for m in self._messages if m["kind"] in kinds]
