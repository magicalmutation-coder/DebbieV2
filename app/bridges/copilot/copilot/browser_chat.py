"""Browser-backed chat transport for the Copilot bridge.

Microsoft's Copilot chat socket now answers a *non-browser* client with a
Cloudflare ``challenge`` frame (``event:"challenge", method:null``) that the
pure-HTTP :mod:`copilot.driver` cannot satisfy — any token it can mint is
rejected and the socket stalls. A WebSocket opened **from the page context of a
real browser** passes Cloudflare's gate with no challenge at all, because it
inherits the browser's TLS/JS fingerprint and cookies.

This module runs that page-context socket on a dedicated worker thread (the
Playwright sync API must stay on one thread) and exposes it behind the same
streaming interface the bridge already uses:

    client = BrowserCopilotClient()
    for chunk in client.stream("hello"):
        ...

Only the chat transport lives here; sign-in and token minting stay in
:mod:`copilot.browser`.
"""

import base64
import json
import queue
import threading
import time
from typing import Generator, Optional, Union

from .browser import BrowserCopilot
from .models import Conversation, ImageResponse
from .protocol import CONSENTS_FRAME, SET_OPTIONS_FRAME

COPILOT_ORIGIN = "https://copilot.microsoft.com/"
CHAT_WS_BASE = "wss://copilot.microsoft.com/c/api/chat?api-version=2"

# How long the socket may stay silent between frames before we give up, and the
# hard ceiling on a single turn.
IDLE_TIMEOUT = 60
TURN_TIMEOUT = 900
POLL_INTERVAL = 0.08

# Runs in the page: mint a conversation (when resuming, the id is supplied) and
# drive the chat socket, buffering every frame in ``window.__cc`` for the worker
# to poll. Set up fresh per turn so stale state can't leak between requests.
_START_JS = """(args) => {
  const {token, conversationId, prompt, setOptions, consents} = args;
  window.__cc = {frames: [], state: 'init', cid: conversationId || null, err: null};
  return (async () => {
    let cid = conversationId;
    if (!cid) {
      const r = await fetch('/c/api/conversations', {
        method: 'POST', headers: {Authorization: 'Bearer ' + token}
      });
      if (!r.ok) { window.__cc.state = 'error'; window.__cc.err = 'create HTTP ' + r.status; return null; }
      cid = (await r.json()).id;
    }
    window.__cc.cid = cid;
    const url = '""" + CHAT_WS_BASE + """&clientSessionId=' + crypto.randomUUID() +
                '&accessToken=' + encodeURIComponent(token);
    const ws = new WebSocket(url);
    window.__cc.ws = ws;
    ws.onopen = () => {
      window.__cc.state = 'open';
      ws.send(JSON.stringify(setOptions));
      ws.send(JSON.stringify(consents));
      ws.send(JSON.stringify({
        event: 'send', conversationId: cid,
        content: [{type: 'text', text: prompt}], mode: 'smart', context: {}
      }));
    };
    ws.onmessage = (e) => {
      const s = String(e.data);
      window.__cc.frames.push(s);
      try {
        const m = JSON.parse(s);
        if (m.event === 'done') window.__cc.state = 'done';
        else if (m.event === 'error') { window.__cc.state = 'error'; window.__cc.err = m.errorCode || 'error'; }
      } catch (err) {}
    };
    ws.onerror = () => { window.__cc.state = 'error'; window.__cc.err = window.__cc.err || 'socket error'; };
    ws.onclose = () => {
      if (window.__cc.state !== 'done' && window.__cc.state !== 'error') window.__cc.state = 'closed';
    };
    return cid;
  })();
}"""

_POLL_JS = """(cursor) => {
  const cc = window.__cc || {frames: [], state: 'closed', cid: null, err: null};
  return {frames: cc.frames.slice(cursor), state: cc.state, cid: cc.cid, err: cc.err, total: cc.frames.length};
}"""

# Download a generated image from inside the signed-in page. Copilot hands back a
# URL that only resolves for the session that requested it, so a plain HTTP GET
# from the bridge process 401s; fetching in page context carries the cookies and
# dodges CORS. Returns base64 because the Playwright bridge can't hand back raw
# bytes from page.evaluate.
_FETCH_JS = """(url) => {
  return (async () => {
    try {
      const r = await fetch(url, {credentials: 'include'});
      if (!r.ok) return {ok: false, status: r.status, error: 'HTTP ' + r.status};
      const bytes = new Uint8Array(await r.arrayBuffer());
      let bin = '';
      const CHUNK = 0x8000;
      for (let i = 0; i < bytes.length; i += CHUNK) {
        bin += String.fromCharCode.apply(null, bytes.subarray(i, i + CHUNK));
      }
      return {
        ok: true,
        contentType: r.headers.get('content-type') || '',
        base64: btoa(bin),
      };
    } catch (err) {
      return {ok: false, status: 0, error: String(err)};
    }
  })();
}"""


class _Stream:
    """Iterable wrapper exposing the conversation id, mirroring ChatStream."""

    def __init__(self, chunks: Generator, conversation_id: Optional[str]):
        self._chunks = chunks
        self.conversation_id = conversation_id

    def __iter__(self):
        for item in self._chunks:
            if isinstance(item, Conversation):
                self.conversation_id = item.conversation_id
            else:
                yield item


class BrowserCopilotClient:
    """Drop-in replacement for :class:`copilot.client.CopilotClient`.

    Speaks the chat protocol through a persistent, signed-in browser page so
    Cloudflare never challenges the turn. Only the subset the bridge needs is
    implemented: :meth:`stream` and :meth:`chat`.
    """

    def __init__(
        self,
        profile_dir: Optional[str] = None,
        headless: bool = True,
        proxy: Optional[str] = None,
    ):
        kwargs = {"headless": headless, "proxy": proxy}
        if profile_dir is not None:
            kwargs["profile_dir"] = profile_dir
        self._worker = _BrowserChatWorker(**kwargs)

    def stream(self, prompt: str, conversation_id: Optional[str] = None, **kwargs) -> _Stream:
        return _Stream(self._worker.stream(prompt, conversation_id), conversation_id)

    def fetch_image(self, url: str, timeout: float = 60.0) -> dict:
        """Download a generated image through the signed-in page.

        Returns ``{"content_type": str, "data": bytes}`` on success. Must be
        called from the bridge's request thread — it shares the one browser the
        worker thread owns, so it queues behind any in-flight chat turn.
        """
        kind, value = self._worker.fetch_image(url, timeout)
        if kind == "error":
            raise value
        return value

    def chat(self, prompt: str, conversation_id: Optional[str] = None, **kwargs):
        text = []
        images = []
        s = self.stream(prompt, conversation_id=conversation_id)
        for item in s:
            if isinstance(item, str):
                text.append(item)
            elif isinstance(item, ImageResponse):
                images.append(item)
        reply = _Reply("".join(text), s.conversation_id)
        reply.images = images
        return reply


class _Reply:
    def __init__(self, text: str, conversation_id: Optional[str]):
        self.text = text
        self.conversation_id = conversation_id
        self.images: list = []


class _BrowserChatWorker:
    """Owns the Playwright browser on one thread; serves turns over a queue."""

    def __init__(self, profile_dir: Optional[str] = None, headless: bool = True, proxy=None):
        self._profile_dir = profile_dir
        self._headless = headless
        self._proxy = proxy
        self._jobs: "queue.Queue" = queue.Queue()
        self._thread = threading.Thread(target=self._run, name="copilot-browser-chat", daemon=True)
        self._thread.start()

    # -- caller side --------------------------------------------------------

    def stream(self, prompt: str, conversation_id: Optional[str] = None):
        out: "queue.Queue" = queue.Queue()
        self._jobs.put(("chat", prompt, conversation_id, out))
        while True:
            kind, value = out.get()
            if kind == "text":
                yield value
            elif kind == "image":
                yield value
            elif kind == "conversation":
                yield Conversation(value, [])
            elif kind == "done":
                return
            elif kind == "error":
                raise value

    def fetch_image(self, url: str, timeout: float = 60.0):
        """Queue a page-context download and block for its result."""
        out: "queue.Queue" = queue.Queue()
        self._jobs.put(("fetch", url, None, out))
        return out.get()

    # -- worker side --------------------------------------------------------

    def _run(self) -> None:
        bot = None
        try:
            while True:
                job = self._jobs.get()
                if job is None:
                    break
                kind, first, second, out = job
                try:
                    if bot is None:
                        bot = BrowserCopilot(
                            headless=self._headless, proxy=self._proxy,
                            **({"profile_dir": self._profile_dir} if self._profile_dir else {}),
                        )
                        bot.start()
                    if kind == "fetch":
                        self._fetch(bot, first, out)
                    else:
                        self._turn(bot, first, second, out)
                except Exception as exc:
                    out.put(("error", exc))
                    continue
                out.put(("done", None))
        finally:
            if bot is not None:
                try:
                    bot.close()
                except Exception:
                    pass

    def _fetch(self, bot: BrowserCopilot, url: str, out: "queue.Queue") -> None:
        """Download ``url`` in page context and post back decoded bytes.

        On failure this raises, and :meth:`_run` turns that into an
        ``("error", exc)`` result for the caller.
        """
        bot.start()
        page = bot._page
        result = page.evaluate(_FETCH_JS, url) or {}
        if not result.get("ok"):
            raise RuntimeError(
                f"Could not download the generated image ({result.get('error') or 'unknown error'}): {url}"
            )
        out.put((
            "image-bytes",
            {
                "content_type": result.get("contentType") or "image/png",
                "data": base64.b64decode(result["base64"]),
            },
        ))

    def _turn(self, bot: BrowserCopilot, prompt: str, conversation_id, out: "queue.Queue") -> None:
        bot.start()
        page = bot._page
        if not page.url.startswith(COPILOT_ORIGIN.rstrip("/")):
            page.goto(COPILOT_ORIGIN, wait_until="domcontentloaded")
            page.wait_for_timeout(1500)

        token = bot.access_token()
        if not token:
            raise RuntimeError(
                "Not signed in — run `python -m copilot login` (or refresh-session.bat) first."
            )

        cid = page.evaluate(
            _START_JS,
            {
                "token": token,
                "conversationId": conversation_id,
                "prompt": prompt,
                "setOptions": SET_OPTIONS_FRAME,
                "consents": CONSENTS_FRAME,
            },
        )
        if not cid:
            raise RuntimeError("Failed to open the Copilot chat socket (conversation create failed).")
        out.put(("conversation", cid))

        cursor = 0
        image_prompt = None
        last_activity = time.time()
        started = time.time()
        while True:
            state = page.evaluate(_POLL_JS, cursor)
            frames = state.get("frames") or []
            cursor += len(frames)
            if frames:
                last_activity = time.time()
            for raw in frames:
                try:
                    msg = json.loads(raw)
                except ValueError:
                    continue
                event = msg.get("event")
                if event == "appendText":
                    text = msg.get("text")
                    if text:
                        out.put(("text", text))
                elif event == "generatingImage":
                    # Announced before the image exists; remember the prompt so
                    # the imageGenerated frame that follows can be labelled.
                    image_prompt = msg.get("prompt")
                elif event == "imageGenerated":
                    url = msg.get("url")
                    if not url:
                        continue
                    out.put((
                        "image",
                        ImageResponse(
                            url,
                            image_prompt or msg.get("prompt") or "",
                            {"preview": msg.get("thumbnailUrl")},
                        ),
                    ))
                elif event == "error":
                    raise RuntimeError(f"Copilot error: {msg.get('errorCode') or msg}")

            state_name = state.get("state")
            if state_name == "done":
                return
            if state_name == "error":
                raise RuntimeError(f"Copilot error: {state.get('err') or 'unknown error'}")
            if state_name == "closed":
                raise RuntimeError("Copilot chat socket closed unexpectedly.")

            now = time.time()
            if now - last_activity > IDLE_TIMEOUT:
                raise TimeoutError(f"Copilot chat socket went silent for {IDLE_TIMEOUT}s.")
            if now - started > TURN_TIMEOUT:
                raise TimeoutError(f"Copilot turn exceeded {TURN_TIMEOUT}s.")
            time.sleep(POLL_INTERVAL)
