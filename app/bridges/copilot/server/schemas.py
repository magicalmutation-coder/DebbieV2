"""Pydantic request models for the OpenAI-compatible endpoints."""

from typing import Any, List, Optional, Union

from pydantic import BaseModel

from .config import MODEL_NAME


class ChatMessage(BaseModel):
    role: str
    # content is a plain string, or OpenAI "content parts" (list of dicts), or
    # null for assistant messages that only carry tool calls.
    content: Optional[Union[str, List[Any]]] = None
    # Tool-calling extras: assistant messages may carry ``tool_calls``; tool
    # result messages carry ``tool_call_id`` (and sometimes ``name``).
    tool_calls: Optional[List[Any]] = None
    tool_call_id: Optional[str] = None
    name: Optional[str] = None


class ChatCompletionRequest(BaseModel):
    messages: List[ChatMessage]
    model: Optional[str] = MODEL_NAME
    stream: bool = False
    # Copilot's own conversation id (returned in earlier responses). Pass it back
    # to continue that thread; omit it to start a fresh conversation. Outside
    # OpenAI's schema, but standard clients can set it via extra_body.
    conversation_id: Optional[str] = None
    # OpenAI function-calling: ``tools`` is a list of {"type":"function",
    # "function":{...}} objects. Copilot has no native tools, so the bridge
    # advertises them in the prompt and parses calls back out of the text.
    tools: Optional[List[Any]] = None
    tool_choice: Optional[Any] = None
    # Any other OpenAI fields (temperature, max_tokens, ...) are accepted and
    # ignored — Copilot's consumer protocol doesn't expose those knobs.
