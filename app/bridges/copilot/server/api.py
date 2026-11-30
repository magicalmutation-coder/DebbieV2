"""FastAPI app wiring Copilot onto the OpenAI Chat Completions API."""

import os
import sys
import threading
import time
import urllib.parse
import uuid

from fastapi import FastAPI, Query
from fastapi.responses import JSONResponse, Response, StreamingResponse

from copilot import CopilotClient
from copilot.models import ImageResponse

from .config import MODEL_NAME, RATE_LIMIT_BURST, RATE_LIMIT_RPM
from .metrics import metrics
from .openai_format import (
    completion_response,
    new_id,
    sse_event,
    stream_chunk,
)
from .prompt import content_text, messages_to_prompt
from .ratelimit import TokenBucket
from .schemas import ChatCompletionRequest
from .toolcalls import ToolCallStream, collect

_DEBUG_LOG = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bridge-debug.log"
)

_VERBOSE = os.environ.get("VERBOSE", "").lower() in ("1", "true", "yes")
# bridge-debug.log grows fast — only write it when LOG=1.
_LOG_FILE = os.environ.get("LOG", "").lower() in ("1", "true", "yes")


def _dbg(msg: str) -> None:
    """Print to console when VERBOSE=1, or feed the TUI log when it is active."""
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    if _LOG_FILE:
        try:
            with open(_DEBUG_LOG, "a", encoding="utf-8") as fh:
                fh.write(line + "\n")
        except Exception:
            pass
    if metrics.tui_active:
        metrics.log(line)
    elif _VERBOSE:
        print(line, flush=True)

app = FastAPI(title="Copilot OpenAI-compatible API", version="1.0.0")
# Server must never pop a visible browser mid-request: chat and token refresh
# are plain HTTP, and if the session is gone entirely the request fails with a
# message to run `python -m copilot login` out of band.
client = CopilotClient(interactive_clear=False)

_CLEARANCE_HELP = (
    "Copilot asked for human verification before answering. Open copilot.com in "
    "your browser, pass the check, then retry (or run `python -m copilot login`)."
)

# Self-imposed rate limit on top of the concurrency lock below: this caps
# requests-per-minute, the lock caps requests-in-flight. See server/ratelimit.py.
_rate_limiter = TokenBucket(RATE_LIMIT_RPM, RATE_LIMIT_BURST)


def _rate_limited_response():
    """Spend a token; return an OpenAI-shaped 429 if none left, else ``None``."""
    allowed, wait = _rate_limiter.try_acquire()
    if allowed:
        return None
    secs = max(1, round(wait))
    return JSONResponse(
        status_code=429,
        headers={"Retry-After": str(secs)},
        content={"error": {
            "message": (
                f"Rate limit exceeded (>{RATE_LIMIT_RPM:g} req/min). "
                f"Retry in {secs}s."
            ),
            "type": "rate_limit_error",
            "code": "rate_limit_exceeded",
        }},
    )

# Copilot's per-account chat socket doesn't tolerate concurrent conversations
# from one process (parallel requests error out or hang). This server bridges a
# single signed-in account, so we serialize upstream calls: concurrent HTTP
# requests queue here and run one at a time. Predictable, at the cost of
# parallelism — fine for a personal bridge.
_upstream_lock = threading.Lock()


def _tool_call_chunk(cid, created, model, index, call):
    """An SSE chunk carrying one complete OpenAI ``tool_calls`` delta."""
    return sse_event(
        stream_chunk(
            cid, created, model,
            {"tool_calls": [{
                "index": index,
                "id": call["id"],
                "type": "function",
                "function": {"name": call["name"], "arguments": call["arguments"]},
            }]},
        )
    )


def _stream(prompt: str, model: str, conversation_id=None, t0=None, rid: str = ""):
    """Yield OpenAI ``chat.completion.chunk`` SSE events for ``prompt``.

    ``conversation_id`` continues an existing Copilot thread; ``None`` starts a
    fresh one (its id is emitted on the final chunk). Model text is scanned for
    ``<tool_call>`` blocks, which are surfaced as OpenAI ``tool_calls`` deltas.
    ``t0`` is the caller's request-start timestamp, for the VERBOSE timings — it
    has to be passed in because a generator can't see the caller's locals.
    """
    t0 = time.time() if t0 is None else t0
    cid = new_id()
    created = int(time.time())
    scanner = ToolCallStream()
    index = -1
    had_calls = False
    emitted = []
    text_len = 0
    response_parts = []
    first_content = False
    ended = False
    metrics.queue_enter(rid)
    try:
        with _upstream_lock:  # one upstream chat at a time (released on disconnect)
            metrics.queue_exit(rid)
            metrics.upstream_enter(rid)
            try:
                yield sse_event(stream_chunk(cid, created, model, {"role": "assistant"}))
                if _VERBOSE:
                    _dbg(f"  .. upstream lock acquired after {time.time()-t0:.1f}s, streaming from Copilot…")
                stream = client.stream(prompt, conversation_id=conversation_id)
                images = []
                # Text and images share one stream; keep both (drop Conversation
                # markers, which only carry the thread id we already have).
                pieces = (
                    p for p in stream
                    if isinstance(p, (str, ImageResponse)) and p
                )
                for piece in pieces:
                    if isinstance(piece, ImageResponse):
                        images.append(piece)
                        if _VERBOSE:
                            _dbg(f"  .. image generated: {piece.url[:100]}")
                        continue
                    response_parts.append(piece)
                    metrics.stream_delta(rid, piece)
                    for kind, value in scanner.feed(piece):
                        if kind == "content":
                            if not first_content:
                                metrics.first_token(rid)
                                first_content = True
                            text_len += len(value)
                            if _VERBOSE and text_len % 500 < len(value):
                                _dbg(f"  .. stream progress: {text_len} chars received")
                            yield sse_event(stream_chunk(cid, created, model, {"content": value}))
                        else:
                            index += 1
                            had_calls = True
                            emitted.append(value["name"])
                            if _VERBOSE:
                                _dbg(f"  .. tool_call #{index}: {value['name']}({value['arguments'][:80]})")
                            yield _tool_call_chunk(cid, created, model, index, value)
                for kind, value in scanner.finish():
                    if kind == "content":
                        if not first_content:
                            metrics.first_token(rid)
                            first_content = True
                        text_len += len(value)
                        yield sse_event(stream_chunk(cid, created, model, {"content": value}))
                    else:
                        index += 1
                        had_calls = True
                        emitted.append(value["name"])
                        yield _tool_call_chunk(cid, created, model, index, value)
                _dbg(f"  -> stream done calls={emitted} text_len={text_len} images={len(images)} convo={stream.conversation_id} in {time.time()-t0:.1f}s")
                # Copilot's conversation id is known once the stream has run; emit it
                # on the final chunk so callers can track the upstream thread. Any
                # generated images ride on that same final chunk.
                yield sse_event(
                    stream_chunk(
                        cid, created, model, {},
                        finish="tool_calls" if had_calls else "stop",
                        conversation_id=stream.conversation_id,
                        images=images,
                    )
                )
                metrics.request_end(
                    rid, status="ok", text_len=text_len,
                    conversation_id=stream.conversation_id,
                    images=len(images), calls=emitted,
                    response="".join(response_parts),
                )
                ended = True
            finally:
                metrics.upstream_exit(rid)
    except Exception as exc:  # surface errors to the client instead of hanging
        metrics.request_end(
            rid, status="error", error=str(exc), response="".join(response_parts)
        )
        ended = True
        yield sse_event(
            stream_chunk(cid, created, model, {"content": f"\n[error: {exc}]"}, finish="error")
        )
    finally:
        metrics.queue_exit(rid)
        metrics.upstream_exit(rid)
        if not ended:
            metrics.request_end(
                rid, status="error", error="client disconnected",
                response="".join(response_parts),
            )
    yield "data: [DONE]\n\n"


@app.get("/v1/models")
def list_models():
    return {
        "object": "list",
        "data": [
            {"id": MODEL_NAME, "object": "model", "created": 0, "owned_by": "microsoft"}
        ],
    }


@app.post("/v1/chat/completions")
def chat_completions(req: ChatCompletionRequest):
    tools = req.tools if req.tools and req.tool_choice != "none" else None
    prompt = messages_to_prompt(req.messages, tools=tools, tool_choice=req.tool_choice)
    if not prompt.strip():
        return JSONResponse(
            status_code=400,
            content={"error": {"message": "no text content in messages", "type": "invalid_request_error"}},
        )
    model = req.model or MODEL_NAME
    tool_names = [
        (t.get("function") or {}).get("name")
        for t in (tools or [])
        if isinstance(t, dict)
    ]
    last_user = next(
        (content_text(m.content) for m in reversed(req.messages) if m.role == "user"), ""
    )
    _dbg(
        f"REQ stream={req.stream} model={model} msgs={len(req.messages)} "
        f"tools={tool_names} convo={req.conversation_id} "
        f"prompt_len={len(prompt)} last_user={last_user[:120]!r}"
    )
    _t0 = time.time()
    rid = uuid.uuid4().hex[:8]
    metrics.request_start(
        rid, model=model, stream=req.stream,
        conversation_id=req.conversation_id, prompt=last_user, tools=tool_names,
    )

    # Enforce the per-minute ceiling before touching the upstream lock, so excess
    # callers get a fast 429 instead of piling up behind the serialized queue.
    limited = _rate_limited_response()
    if limited is not None:
        _dbg(f"  -> 429 rate-limited after {time.time()-_t0:.1f}s")
        metrics.request_end(rid, status="rate_limited")
        return limited

    if _VERBOSE:
        _dbg(f"  .. waiting for upstream lock (queue: {_upstream_lock.locked()})")

    if req.stream:
        return StreamingResponse(
            _stream(prompt, model, req.conversation_id, t0=_t0, rid=rid),
            media_type="text/event-stream",
        )

    try:
        metrics.queue_enter(rid)
        with _upstream_lock:  # serialize: one upstream chat at a time
            metrics.queue_exit(rid)
            metrics.upstream_enter(rid)
            try:
                if _VERBOSE:
                    _dbg(f"  .. upstream lock acquired after {time.time()-_t0:.1f}s, calling Copilot…")
                reply = client.chat(prompt, conversation_id=req.conversation_id)
            finally:
                metrics.upstream_exit(rid)
    except Exception as exc:
        metrics.queue_exit(rid)
        metrics.upstream_exit(rid)
        metrics.request_end(rid, status="error", error=str(exc))
        _dbg(f"  -> 502 upstream error after {time.time()-_t0:.1f}s: {exc}")
        return JSONResponse(
            status_code=502,
            content={"error": {"message": str(exc), "type": "upstream_error"}},
        )
    finally:
        metrics.queue_exit(rid)
    content, calls = collect(reply.text)
    _dbg(f"  -> chat done calls={[c['name'] for c in calls]} text_len={len(reply.text)} images={len(reply.images)} convo={reply.conversation_id} in {time.time()-_t0:.1f}s")
    metrics.request_end(
        rid, status="ok", text_len=len(reply.text),
        conversation_id=reply.conversation_id,
        images=len(reply.images), calls=[c["name"] for c in calls],
        response=reply.text,
    )
    if calls:
        return completion_response(
            content, model, reply.conversation_id,
            tool_calls=calls, finish_reason="tool_calls", images=reply.images,
        )
    return completion_response(
        content or reply.text, model, reply.conversation_id, images=reply.images
    )


@app.get("/")
def root():
    return {
        "service": "Copilot OpenAI-compatible API",
        "endpoints": ["/v1/models", "/v1/chat/completions", "/v1/image"],
    }


# Hosts a generated-image URL is allowed to point at. The /v1/image endpoint
# fetches through the signed-in Copilot page, so an unrestricted version would
# hand this session's cookies to whatever host the caller named. Extend with
# IMAGE_HOST_ALLOW=example.com,cdn.example.com if Copilot starts serving images
# from somewhere new.
IMAGE_HOST_ALLOW = tuple(
    host.strip().lower()
    for host in os.environ.get(
        "IMAGE_HOST_ALLOW",
        "bing.com,copilot.microsoft.com,microsoft.com,msn.com,azureedge.net",
    ).split(",")
    if host.strip()
)


def _image_host_allowed(url: str) -> bool:
    """True when ``url`` is http(s) on a host the image fetch may contact."""
    try:
        parsed = urllib.parse.urlparse(url)
    except ValueError:
        return False
    if parsed.scheme not in ("http", "https"):
        return False
    host = (parsed.hostname or "").lower()
    return any(host == allow or host.endswith("." + allow) for allow in IMAGE_HOST_ALLOW)


@app.get("/v1/image")
def fetch_image(url: str = Query(..., description="Image URL from a completion's images[]")):
    """Download an image Copilot generated, using the signed-in session.

    Copilot's image URLs are short-lived and only resolve for the session that
    produced them, so this proxies the bytes through the bridge's browser. Call
    it promptly — the URL expires.
    """
    if not _image_host_allowed(url):
        return JSONResponse(
            status_code=400,
            content={"error": {
                "message": (
                    f"Refusing to fetch an image from a host outside the allowlist "
                    f"({', '.join(IMAGE_HOST_ALLOW)})."
                ),
                "type": "invalid_request_error",
            }},
        )
    try:
        got = client.fetch_image(url)
    except Exception as exc:
        _dbg(f"  -> image fetch failed: {exc}")
        return JSONResponse(
            status_code=502,
            content={"error": {"message": str(exc), "type": "upstream_error"}},
        )
    _dbg(f"  -> image fetched {len(got['data'])} bytes {got['content_type']}")
    return Response(
        content=got["data"],
        media_type=got["content_type"],
        headers={"Cache-Control": "no-store"},
    )
