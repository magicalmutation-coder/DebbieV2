"""Flatten an OpenAI ``messages`` array into a single Copilot prompt.

Copilot's protocol has no role/system channel — it takes one prompt string per
turn — so we collapse the whole conversation into one piece of text. Copilot also
caps that string (a prompt past ~10 KB comes back as ``errorCode``
``text-too-long``), and an agent's system prompt alone can blow past the cap, so
the flattening is budgeted: the newest turn is kept, then as much of the rest as
fits, with the system prompt taking whatever room is left.

Function calling is emulated the same way: the available tools are described in
the prompt and the model is asked to answer with ``<tool_call>`` blocks, which
:mod:`server.toolcalls` parses back into OpenAI ``tool_calls``.
"""

import json
import os
from typing import Any, Iterable, List, Optional, Tuple, Union

from .schemas import ChatMessage
from .toolcalls import render_tool_call

# Copilot rejects prompts over ~10,240 chars with ``text-too-long``; stay under
# it with a margin. Override with COPILOT_MAX_PROMPT_CHARS.
MAX_PROMPT_CHARS = int(os.environ.get("COPILOT_MAX_PROMPT_CHARS", "9600"))

# Marker inserted where text was elided, and how much of a trimmed string is
# kept from the front (the rest comes from the end).
_OMIT = "\n...\n"
_HEAD_SHARE = 0.6

_TOOL_PROTOCOL = (
    "You can call the tools listed below. To call one or more tools, reply with "
    "ONLY one or more blocks in exactly this form and no other text. Do not wrap "
    "them in code fences and do not add commentary:\n"
    '<tool_call>{"name": "TOOL_NAME", "arguments": { ... }}</tool_call>\n'
    "CRITICAL: You have no other way to use a tool. Never claim a tool ran, and "
    "never invent or describe a tool's output, unless you emitted a <tool_call> "
    "block for it in this exact reply. If the user asks for anything that needs a "
    "tool, emit the <tool_call> block instead of answering from memory. Only "
    "answer normally when no tool is needed."
)

_TOOL_REMINDER = (
    'Reminder: to actually use a tool, output ONLY <tool_call>{"name": "...", '
    '"arguments": { ... }}</tool_call> right now. Never fabricate results.'
)


def content_text(content: Optional[Union[str, List[Any]]]) -> str:
    """Extract plain text from a message's content (string or content-parts)."""
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    parts = []
    for part in content:
        if isinstance(part, dict):
            if part.get("type") == "text":
                parts.append(part.get("text", ""))
        else:
            parts.append(str(part))
    return "\n".join(p for p in parts if p)


def _tool_specs(tools: Iterable[Any]) -> List[Tuple[str, str, Any]]:
    """Normalize OpenAI tool objects to ``(name, description, parameters)``."""
    specs = []
    for tool in tools or []:
        fn = tool.get("function", tool) if isinstance(tool, dict) else tool
        if not isinstance(fn, dict):
            continue
        name = fn.get("name")
        if not name:
            continue
        specs.append((name, fn.get("description", ""), fn.get("parameters", {})))
    return specs


def render_tools(tools: Iterable[Any]) -> str:
    """Describe available tools plus the calling convention."""
    specs = _tool_specs(tools)
    if not specs:
        return ""
    lines = [_TOOL_PROTOCOL, "", "# Available tools"]
    for name, desc, params in specs:
        lines.append(f"- {name}: {desc}")
        lines.append(f"  parameters: {json.dumps(params)}")
    return "\n".join(lines)


def _message_text(m: ChatMessage) -> str:
    """One conversation line's text, including any assistant tool calls."""
    text = content_text(m.content)
    for call in m.tool_calls or []:
        fn = call.get("function", call) if isinstance(call, dict) else call
        if not isinstance(fn, dict):
            continue
        block = render_tool_call(fn.get("name", ""), fn.get("arguments", ""))
        text = f"{text}\n{block}" if text else block
    return text


def _clamp(text: str, limit: int) -> str:
    """Trim ``text`` to at most ``limit`` chars, eliding the middle."""
    if limit <= 0:
        return ""
    if len(text) <= limit:
        return text
    if limit <= len(_OMIT) + 8:
        return text[:limit]
    head = int((limit - len(_OMIT)) * _HEAD_SHARE)
    tail = limit - len(_OMIT) - head
    return f"{text[:head]}{_OMIT}{text[-tail:]}"


def _tail(text: str, limit: int) -> str:
    """Keep the last ``limit`` chars of ``text``, marking what was dropped."""
    if limit <= 0:
        return ""
    if len(text) <= limit:
        return text
    if limit <= len(_OMIT) + 8:
        return text[-limit:]
    return f"{_OMIT}{text[-(limit - len(_OMIT)):]}"


def _tool_reminder(tool_choice: Any) -> str:
    """A strong, last-minute nudge toward the calling convention."""
    force = ""
    if isinstance(tool_choice, dict):
        name = (tool_choice.get("function") or {}).get("name")
        if name:
            force = f" You MUST call the tool {name} in this reply."
    return _TOOL_REMINDER + force


def messages_to_prompt(
    messages: List[ChatMessage],
    limit: int = MAX_PROMPT_CHARS,
    tools: Optional[Iterable[Any]] = None,
    tool_choice: Optional[Any] = None,
) -> str:
    """Flatten an OpenAI ``messages`` array into a single Copilot prompt."""
    system = "\n\n".join(
        content_text(m.content) for m in messages if m.role == "system" and m.content
    )
    tool_text = render_tools(tools) if tools else ""
    if tool_text:
        system = f"{system}\n\n{tool_text}" if system else tool_text

    convo = [m for m in messages if m.role != "system"]

    if len(convo) == 1 and convo[0].role == "user" and not tools:
        body = content_text(convo[0].content)  # simple single-turn request
    else:
        labels = {"user": "User", "assistant": "Assistant", "tool": "Tool result"}
        lines = []
        for m in convo:
            label = labels.get(m.role, m.role.capitalize())
            lines.append(f"{label}: {_message_text(m)}")
        if tools:
            lines.append(_tool_reminder(tool_choice))
        lines.append("Assistant:")  # cue Copilot to continue
        body = "\n".join(lines)

    if not system and not body:
        return ""

    # Keep the newest content (the tail of the flattened conversation) and hand
    # the system prompt whatever budget remains, trimming it from the middle.
    if len(body) >= limit:
        return _tail(body, limit)
    room = limit - len(body) - (2 if system else 0)
    system_text = _clamp(system, room) if system else ""
    if system_text and body:
        return f"{system_text}\n\n{body}"
    return system_text or body
