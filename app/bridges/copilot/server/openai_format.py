"""Builders for the OpenAI wire shapes (completions, SSE chunks)."""

import json
import time
import uuid


def new_id() -> str:
    """A fresh ``chatcmpl-...`` id, as the OpenAI API returns."""
    return f"chatcmpl-{uuid.uuid4().hex}"


def tool_call_object(call: dict) -> dict:
    """A single OpenAI ``tool_calls`` entry from our parsed call dict."""
    return {
        "id": call["id"],
        "type": "function",
        "function": {"name": call["name"], "arguments": call["arguments"]},
    }


def image_object(image) -> dict:
    """One generated image in the shape returned under the top-level ``images``.

    Mirrors :class:`~copilot.models.ImageResponse`: the blob ``url`` Copilot
    handed back, the prompt it was generated from, and a thumbnail when offered.
    The URL is short-lived and only fetchable with the session that made it, so
    callers that want the pixels should download it immediately.
    """
    return {
        "url": image.url,
        "prompt": image.prompt or None,
        "preview": (image.metadata or {}).get("preview"),
    }


def completion_response(
    text: str,
    model: str,
    conversation_id=None,
    tool_calls=None,
    finish_reason: str = "stop",
    images=None,
) -> dict:
    """A non-streaming ``chat.completion`` object.

    ``conversation_id`` is Copilot's own conversation id, surfaced as an extra
    top-level field (not part of OpenAI's schema, so standard clients ignore it)
    for callers that want to track the upstream thread. When ``tool_calls`` are
    present the message carries them (and ``content`` is null), matching OpenAI.
    ``images`` is likewise an extra top-level field, emitted only when Copilot
    actually generated an image for the turn.
    """
    message = {"role": "assistant", "content": text or None}
    if tool_calls:
        message["tool_calls"] = [tool_call_object(c) for c in tool_calls]
    payload = {
        "id": new_id(),
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "conversation_id": conversation_id,
        "choices": [
            {
                "index": 0,
                "message": message,
                "finish_reason": finish_reason,
            }
        ],
        "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
    }
    if images:
        payload["images"] = [image_object(i) for i in images]
    return payload


def sse_event(payload: dict) -> str:
    """Serialize a payload as a Server-Sent Events ``data:`` line."""
    return f"data: {json.dumps(payload)}\n\n"


def stream_chunk(
    cid: str, created: int, model: str, delta: dict, finish=None, conversation_id=None,
    images=None,
) -> dict:
    """A single ``chat.completion.chunk`` object for streaming responses.

    ``conversation_id`` (Copilot's upstream id) is added as an extra top-level
    field when known — typically only on the final chunk, since a new
    conversation's id isn't available until the stream has started. ``images``
    rides along the same way, on the final chunk only.
    """
    chunk = {
        "id": cid,
        "object": "chat.completion.chunk",
        "created": created,
        "model": model,
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }
    if conversation_id is not None:
        chunk["conversation_id"] = conversation_id
    if images:
        chunk["images"] = [image_object(i) for i in images]
    return chunk
