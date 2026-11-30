"""Turn Copilot's plain text into OpenAI ``tool_calls``.

Copilot has no native function-calling channel, so the bridge teaches the model a
calling convention: to invoke a tool it replies with

    <tool_call>{"name": "...", "arguments": { ... }}</tool_call>

one block per call. :class:`ToolCallStream` scans the model's text for those
blocks (tolerating a tag split across stream chunks) and yields either content
or finished calls, so the streaming and non-streaming paths can both present
standard OpenAI ``tool_calls``.
"""

import json
import re
import uuid
from typing import List, Optional, Tuple

OPEN_TAG = "<tool_call>"
CLOSE_TAG = "</tool_call>"

_FENCE_RE = re.compile(r"```(?:json)?\s*(\{.*?\})\s*```", re.DOTALL)

# (kind, payload) events: kind is "content" (payload: str) or "call" (payload:
# dict with id/name/arguments-as-JSON-string).
Event = Tuple[str, object]


def new_call_id() -> str:
    return f"call_{uuid.uuid4().hex[:24]}"


def render_tool_call(name: str, arguments) -> str:
    """Serialize a call back into the convention, for replaying history."""
    if isinstance(arguments, str):
        try:
            arguments = json.loads(arguments) if arguments.strip() else {}
        except ValueError:
            arguments = {"_raw": arguments}
    return f'{OPEN_TAG}{json.dumps({"name": name, "arguments": arguments})}{CLOSE_TAG}'


def _parse_call(inner: str) -> Optional[dict]:
    """Parse the body of a ``<tool_call>`` block into an OpenAI-shaped call."""
    inner = (inner or "").strip()
    if not inner:
        return None
    try:
        obj = json.loads(inner)
    except ValueError:
        return None
    if not isinstance(obj, dict):
        return None
    name = obj.get("name") or obj.get("tool") or obj.get("function")
    if not name or not isinstance(name, str):
        return None
    args = obj.get("arguments", obj.get("args", obj.get("parameters", {})))
    args_str = args if isinstance(args, str) else json.dumps(args)
    return {"id": new_call_id(), "name": name, "arguments": args_str}


def _partial_tag_suffix(text: str) -> int:
    """Length of the longest suffix of ``text`` that starts ``<tool_call>``."""
    for k in range(min(len(text), len(OPEN_TAG) - 1), 0, -1):
        if text.endswith(OPEN_TAG[:k]):
            return k
    return 0


class ToolCallStream:
    """Incremental ``<tool_call>`` scanner over streamed model text."""

    def __init__(self) -> None:
        self._buf = ""
        self._in_call = False

    def feed(self, text: str) -> List[Event]:
        self._buf += text
        events: List[Event] = []
        while True:
            if not self._in_call:
                idx = self._buf.find(OPEN_TAG)
                if idx == -1:
                    keep = _partial_tag_suffix(self._buf)
                    if len(self._buf) > keep:
                        events.append(("content", self._buf[: len(self._buf) - keep]))
                        self._buf = self._buf[len(self._buf) - keep :]
                    break
                if idx:
                    events.append(("content", self._buf[:idx]))
                self._buf = self._buf[idx + len(OPEN_TAG) :]
                self._in_call = True
            else:
                idx = self._buf.find(CLOSE_TAG)
                if idx == -1:
                    break
                call = _parse_call(self._buf[:idx])
                self._buf = self._buf[idx + len(CLOSE_TAG) :]
                self._in_call = False
                if call:
                    events.append(("call", call))
        return events

    def finish(self) -> List[Event]:
        events: List[Event] = []
        buf, self._buf = self._buf, ""
        if self._in_call:
            call = _parse_call(buf)
            if call:
                events.append(("call", call))
            elif buf:
                events.append(("content", buf))
        elif buf:
            events.append(("content", buf))
        self._in_call = False
        return events


def salvage_call(text: str) -> Optional[dict]:
    """Best-effort parse of a whole reply that is only a JSON call object.

    Guards against models that skip the ``<tool_call>`` wrapper and just emit
    (possibly fenced) JSON.
    """
    candidate = text.strip()
    fenced = _FENCE_RE.search(candidate)
    if fenced:
        candidate = fenced.group(1).strip()
    if not candidate.startswith("{"):
        return None
    try:
        obj = json.loads(candidate)
    except ValueError:
        return None
    if isinstance(obj, dict) and any(k in obj for k in ("name", "tool", "function")):
        return _parse_call(json.dumps(obj))
    return None


def collect(text: str) -> Tuple[str, List[dict]]:
    """Return ``(content, calls)`` for a complete model reply."""
    stream = ToolCallStream()
    events = stream.feed(text) + stream.finish()
    content = "".join(v for k, v in events if k == "content")
    calls = [v for k, v in events if k == "call"]
    if not calls and not content.strip():
        call = salvage_call(text)
        if call:
            return "", [call]
    return content, calls
