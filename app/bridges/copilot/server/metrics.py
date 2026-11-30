"""Thread-safe runtime metrics and a small event bus for the bridge dashboard.

The FastAPI app publishes request lifecycle events here; the Textual dashboard
consumes them. Nothing here imports the server or the dashboard, so it is safe
to import from either.
"""

from __future__ import annotations

import json
import os
import queue
import threading
import time
from collections import deque
from typing import Any, Deque, Dict, List, Optional, Tuple

_ENCODER = None


def _encoder():
    """Lazy tiktoken encoder; ``False`` means fall back to chars/4."""
    global _ENCODER
    if _ENCODER is None:
        try:
            import tiktoken

            _ENCODER = tiktoken.get_encoding("cl100k_base")
        except Exception:
            _ENCODER = False
    return _ENCODER


def count_tokens(text: str) -> int:
    """Best-effort token count. Copilot has no usage field, so this is local."""
    if not text:
        return 0
    enc = _encoder()
    if enc:
        try:
            return len(enc.encode(text))
        except Exception:
            pass
    return max(1, len(text) // 4)


_TEXT_LIMIT = 20000


def _clip(text: str, limit: int = _TEXT_LIMIT) -> Tuple[str, bool]:
    text = text or ""
    if len(text) <= limit:
        return text, False
    return text[:limit], True


def _level_for(line: str) -> str:
    low = line.lower()
    if "error" in low or "failed" in low or "exception" in low:
        return "error"
    if "rate-limited" in low or "429" in low:
        return "warn"
    if "done" in low or " ok" in low:
        return "success"
    if "req " in low or line.startswith("REQ"):
        return "request"
    return "info"


class Metrics:
    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._events: "queue.Queue[tuple[float, str, dict[str, Any]]]" = queue.Queue(
            maxsize=1000
        )
        self.tui_active = False

        self.started_at = time.time()
        self.total = 0
        self.active = 0
        self.completed = 0
        self.errors = 0
        self.rate_limited = 0
        self.tokens_in = 0
        self.tokens_out = 0

        self.upstream_busy = False
        self.upstream_rid: Optional[str] = None
        self.upstream_since = 0.0
        self._queued: set[str] = set()

        self._requests: Deque[Dict[str, Any]] = deque(maxlen=200)
        self._active: Dict[str, Dict[str, Any]] = {}
        self._last_exchange: Optional[Dict[str, Any]] = None
        self._exchanges: Deque[Dict[str, Any]] = deque(maxlen=20)
        self._latencies: Deque[float] = deque(maxlen=30)
        self._ttfts: Deque[float] = deque(maxlen=30)
        self._tps_values: Deque[float] = deque(maxlen=30)
        self._tool_counts: Dict[str, int] = {}
        self._last_error: Optional[Dict[str, Any]] = None
        self._rate_buckets: Deque[int] = deque([0] * 60, maxlen=60)
        self._last_bucket = int(time.time())
        self._auth_cache: Optional[Dict[str, Any]] = None
        self._auth_checked = 0.0

    # -- event bus ---------------------------------------------------------
    def event(self, kind: str, **data: Any) -> None:
        if not self.tui_active:
            return
        try:
            self._events.put_nowait((time.time(), kind, data))
        except queue.Full:
            pass

    def log(self, line: str, level: Optional[str] = None) -> None:
        self.event("log", line=line, level=level or _level_for(line))

    def drain_events(self, limit: int = 200) -> List[tuple[float, str, dict[str, Any]]]:
        out: List[tuple[float, str, dict[str, Any]]] = []
        for _ in range(limit):
            try:
                out.append(self._events.get_nowait())
            except queue.Empty:
                break
        return out

    def _exchange_for(self, rid: str) -> Optional[Dict[str, Any]]:
        ex = self._last_exchange
        if ex is not None and ex.get("id") == rid:
            return ex
        for ex in reversed(self._exchanges):
            if ex.get("id") == rid:
                return ex
        return None

    # -- request lifecycle -------------------------------------------------
    def request_start(
        self,
        rid: str,
        *,
        model: str = "",
        stream: bool = False,
        conversation_id: Optional[str] = None,
        prompt: str = "",
        tools: Optional[List[str]] = None,
    ) -> None:
        now = time.time()
        prompt_tokens = count_tokens(prompt)
        prompt_text, prompt_truncated = _clip(prompt)
        rec = {
            "id": rid,
            "started": now,
            "finished": None,
            "status": "running",
            "model": model,
            "stream": bool(stream),
            "conversation_id": conversation_id or "",
            "prompt": (prompt or "").replace("\n", " ")[:120],
            "prompt_tokens": prompt_tokens,
            "response_tokens": 0,
            "tools": list(tools or []),
            "latency": None,
            "ttft": None,
            "tokens_per_sec": 0.0,
            "first_token_at": None,
            "text_len": 0,
            "images": 0,
            "calls": [],
            "error": "",
        }
        ex = {
            "id": rid,
            "prompt": prompt_text,
            "prompt_truncated": prompt_truncated,
            "prompt_tokens": prompt_tokens,
            "response": "",
            "response_truncated": False,
            "completion_tokens": 0,
            "status": "running",
            "started": now,
            "finished": None,
            "latency": None,
            "ttft": None,
            "tokens_per_sec": 0.0,
            "first_token_at": None,
            "model": model,
            "stream": bool(stream),
            "conversation_id": conversation_id or "",
            "error": "",
            "calls": [],
            "images": 0,
        }
        with self._lock:
            self._roll(now)
            self.total += 1
            self.active += 1
            self._rate_buckets[-1] += 1
            self._requests.append(rec)
            self._active[rid] = rec
            self._exchanges.append(ex)
            self._last_exchange = ex
        self.event("request_start", **rec)

    def first_token(self, rid: str) -> None:
        """Record when the first streamed content chunk arrived."""
        now = time.time()
        with self._lock:
            rec = self._active.get(rid)
            if rec is not None and not rec.get("first_token_at"):
                rec["first_token_at"] = now
            ex = self._exchange_for(rid)
            if ex is not None and not ex.get("first_token_at"):
                ex["first_token_at"] = now

    def request_end(
        self,
        rid: str,
        *,
        status: str = "ok",
        text_len: int = 0,
        conversation_id: Optional[str] = None,
        images: int = 0,
        calls: Optional[List[str]] = None,
        error: str = "",
        response: str = "",
    ) -> None:
        now = time.time()
        response_tokens = count_tokens(response)
        with self._lock:
            rec = self._active.pop(rid, None)
            if rec is not None:
                latency = now - rec["started"]
                first_at = rec.get("first_token_at")
                rec["finished"] = now
                rec["latency"] = latency
                rec["status"] = status
                rec["text_len"] = text_len
                rec["response_tokens"] = response_tokens
                rec["images"] = images
                rec["calls"] = list(calls or [])
                rec["error"] = error or ""
                if conversation_id:
                    rec["conversation_id"] = conversation_id
                ttft = (first_at - rec["started"]) if first_at else (
                    latency if not rec.get("stream") else None
                )
                rec["ttft"] = ttft
                rec["tokens_per_sec"] = (
                    response_tokens / latency if response_tokens and latency else 0.0
                )
                if status == "ok":
                    self.completed += 1
                elif status == "rate_limited":
                    self.rate_limited += 1
                else:
                    self.errors += 1
                    self._last_error = {
                        "at": now,
                        "message": error or "unknown error",
                        "rid": rid,
                        "conversation_id": conversation_id or rec.get("conversation_id", ""),
                    }
                if status != "rate_limited":
                    self.tokens_in += rec.get("prompt_tokens", 0)
                    self.tokens_out += response_tokens
                if latency is not None:
                    self._latencies.append(latency)
                if ttft is not None:
                    self._ttfts.append(ttft)
                if rec["tokens_per_sec"]:
                    self._tps_values.append(rec["tokens_per_sec"])
                for call in (calls or []):
                    name = call if isinstance(call, str) else str(call)
                    self._tool_counts[name] = self._tool_counts.get(name, 0) + 1
                self.active = max(0, self.active - 1)
                self._queued.discard(rid)
                if self.upstream_rid == rid:
                    self.upstream_busy = False
                    self.upstream_rid = None
                    self.upstream_since = 0.0
            ex = self._exchange_for(rid)
            if ex is not None:
                response_text, response_truncated = _clip(
                    response or ex.get("response", "")
                )
                ex["response"] = response_text
                ex["response_truncated"] = (
                    ex.get("response_truncated", False) or response_truncated
                )
                ex["completion_tokens"] = response_tokens or count_tokens(ex["response"])
                ex["status"] = status
                ex["finished"] = now
                ex["latency"] = (
                    rec["latency"] if rec is not None else now - ex["started"]
                )
                if conversation_id:
                    ex["conversation_id"] = conversation_id
                ex["error"] = error or ""
                ex["calls"] = list(calls or [])
                ex["images"] = images
                if rec is not None:
                    ex["ttft"] = rec.get("ttft")
                    ex["tokens_per_sec"] = rec.get("tokens_per_sec", 0.0)
        self.event("request_end", id=rid, status=status, error=error or "")

    def stream_delta(self, rid: str, piece: str) -> None:
        """Accumulate streamed text for the live last-exchange box."""
        if not piece:
            return
        with self._lock:
            ex = self._exchange_for(rid)
            if ex is None or ex.get("response_truncated"):
                return
            current = ex.get("response", "")
            remaining = _TEXT_LIMIT - len(current)
            if remaining <= 0:
                ex["response_truncated"] = True
                return
            if len(piece) > remaining:
                ex["response"] = current + piece[:remaining]
                ex["response_truncated"] = True
            else:
                ex["response"] = current + piece

    def refresh_last_exchange_tokens(self) -> None:
        """Re-encode the last exchange and correct the running token totals."""
        with self._lock:
            ex = self._last_exchange
            if not ex:
                return
            new_in = count_tokens(ex.get("prompt", ""))
            new_out = count_tokens(ex.get("response", ""))
            old_in = int(ex.get("prompt_tokens", 0) or 0)
            old_out = int(ex.get("completion_tokens", 0) or 0)
            counted = ex.get("status") not in ("running", "rate_limited")
            ex["prompt_tokens"] = new_in
            ex["completion_tokens"] = new_out
            if counted:
                self.tokens_in = max(0, self.tokens_in + new_in - old_in)
                self.tokens_out = max(0, self.tokens_out + new_out - old_out)
            for rec in self._requests:
                if rec.get("id") == ex.get("id"):
                    rec["prompt_tokens"] = new_in
                    if counted:
                        rec["response_tokens"] = new_out
                    break

    # -- queue / upstream --------------------------------------------------
    def queue_enter(self, rid: str) -> None:
        with self._lock:
            self._queued.add(rid)

    def queue_exit(self, rid: str) -> None:
        with self._lock:
            self._queued.discard(rid)

    def upstream_enter(self, rid: str) -> None:
        with self._lock:
            self.upstream_busy = True
            self.upstream_rid = rid
            self.upstream_since = time.time()
            self._queued.discard(rid)

    def upstream_exit(self, rid: str) -> None:
        with self._lock:
            if self.upstream_rid == rid:
                self.upstream_busy = False
                self.upstream_rid = None
                self.upstream_since = 0.0

    # -- snapshot ----------------------------------------------------------
    def _roll(self, now: float) -> None:
        current = int(now)
        if current <= self._last_bucket:
            return
        gap = min(current - self._last_bucket, 60)
        for _ in range(gap):
            self._rate_buckets.append(0)
        self._last_bucket = current

    def _auth_status(self, now: float) -> Dict[str, Any]:
        if self._auth_cache is not None and now - self._auth_checked < 2.0:
            return self._auth_cache
        path = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
            "session",
            "token.json",
        )
        result: Dict[str, Any] = {"expires_in": None, "oid": "", "path": path}
        try:
            with open(path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            expires = data.get("expires_at")
            if expires:
                result["expires_in"] = max(0.0, float(expires) - now)
            result["oid"] = data.get("oid") or ""
        except Exception:
            pass
        self._auth_cache = result
        self._auth_checked = now
        return result

    def snapshot(self) -> Dict[str, Any]:
        now = time.time()
        with self._lock:
            self._roll(now)
            recent = [dict(r) for r in self._requests][-20:]
            lat = list(self._latencies)
            avg = sum(lat) / len(lat) if lat else 0.0
            sorted_lat = sorted(lat)

            def pct(p: float) -> float:
                if not sorted_lat:
                    return 0.0
                return sorted_lat[
                    min(len(sorted_lat) - 1, int(p * (len(sorted_lat) - 1)))
                ]

            ttfts = list(self._ttfts)
            tps = list(self._tps_values)
            conversations: List[str] = []
            for r in reversed(recent):
                cid = r.get("conversation_id")
                if cid and cid not in conversations:
                    conversations.append(cid)
            return {
                "now": now,
                "uptime": now - self.started_at,
                "total": self.total,
                "active": self.active,
                "completed": self.completed,
                "errors": self.errors,
                "rate_limited": self.rate_limited,
                "tokens_in": self.tokens_in,
                "tokens_out": self.tokens_out,
                "avg_latency": avg,
                "p50": pct(0.5),
                "p95": pct(0.95),
                "max_latency": sorted_lat[-1] if sorted_lat else 0.0,
                "success_rate": (
                    self.completed / (self.completed + self.errors) * 100.0
                    if (self.completed + self.errors)
                    else 0.0
                ),
                "avg_ttft": (sum(ttfts) / len(ttfts)) if ttfts else 0.0,
                "avg_tps": (sum(tps) / len(tps)) if tps else 0.0,
                "ttft_values": ttfts,
                "tps_values": tps,
                "last_latency": lat[-1] if lat else None,
                "upstream_busy": self.upstream_busy,
                "upstream_elapsed": (now - self.upstream_since) if self.upstream_busy else 0.0,
                "queue_depth": len(self._queued),
                "rate_buckets": list(self._rate_buckets),
                "latencies": lat,
                "requests": recent,
                "last_exchange": dict(self._last_exchange) if self._last_exchange else None,
                "exchanges": [dict(e) for e in self._exchanges],
                "tool_counts": dict(self._tool_counts),
                "last_error": dict(self._last_error) if self._last_error else None,
                "auth": self._auth_status(now),
                "conversations": conversations[:8],
            }

    def reset(self) -> None:
        with self._lock:
            self.started_at = time.time()
            self.total = 0
            self.active = 0
            self.completed = 0
            self.errors = 0
            self.rate_limited = 0
            self.tokens_in = 0
            self.tokens_out = 0
            self._requests.clear()
            self._active.clear()
            self._last_exchange = None
            self._exchanges.clear()
            self._latencies.clear()
            self._ttfts.clear()
            self._tps_values.clear()
            self._tool_counts.clear()
            self._last_error = None
            self._rate_buckets = deque([0] * 60, maxlen=60)
            self._last_bucket = int(time.time())
            self._queued.clear()
            self.upstream_busy = False
            self.upstream_rid = None
            self.upstream_since = 0.0


metrics = Metrics()
