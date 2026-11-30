"""Reading list - RSS and Atom feeds, fetched here, cached for fifteen minutes.

The Python port of modules\\rss\\rss.psm1. Same two files, same shapes, same
fifteen-minute cache and the same "keep the last good items when a site fails"
rule, so moving it does not change what the Reading card or the agent sees:

  <data>/feeds.json       {feeds: [{url, name}]}
  <data>/rss-cache.json   {feeds: [{url, name, fetchedAt, error, items: [...]}]}

Under the dashboard PAPY_DATA is the poweragent jobs folder, so those are
jobs\\feeds.json and jobs\\rss-cache.json exactly as before. Standalone, they are
papy/data/.

Stdlib only: urllib + xml.etree. No feedparser, no requests, nothing to install.
"""

import os
import re
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET
from email.utils import parsedate_to_datetime

# The runtime ships in this folder, so the app is a folder and nothing else. Insert
# the folder on sys.path first: a host may run this file with runpy, which does not
# guarantee the script's own directory is importable.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

UA = "papy-rss/2.0 (+poweragent)"
CACHE_SECONDS = 900
PER_FEED = 60

app = App("rss", version="2.0", label="Reading list",
          description="RSS and Atom feeds, fetched on this machine and cached for fifteen minutes.")


# ---- files ---------------------------------------------------------------

def read_feeds():
    doc = app.read_json("feeds.json", {"feeds": []}) or {}
    feeds = doc.get("feeds") if isinstance(doc, dict) else None
    return [f for f in (feeds or []) if isinstance(f, dict) and f.get("url")]


def write_feeds(feeds):
    app.write_json("feeds.json", {"feeds": [{"url": f["url"], "name": f.get("name", "")} for f in feeds]})


def read_cache():
    doc = app.read_json("rss-cache.json", {"feeds": []}) or {}
    feeds = doc.get("feeds") if isinstance(doc, dict) else None
    return [f for f in (feeds or []) if isinstance(f, dict)]


# ---- fetching ------------------------------------------------------------

def _local(tag):
    return tag.rsplit("}", 1)[-1].lower() if isinstance(tag, str) else ""


def _text(node, names):
    for child in node:
        if _local(child.tag) in names:
            return (child.text or "").strip()
    return ""


def _link(node):
    for child in node:
        if _local(child.tag) == "link":
            href = (child.get("href") or "").strip()
            if href:
                return href
            if (child.text or "").strip():
                return child.text.strip()
    return ""


def _when(node):
    for name in ("pubdate", "published", "updated", "date"):
        raw = _text(node, (name,))
        if raw:
            return _epoch(raw)
    return 0.0


def _epoch(raw):
    raw = raw.strip()
    try:
        return parsedate_to_datetime(raw).timestamp()
    except Exception:
        pass
    try:
        iso = raw.replace("Z", "+00:00")
        from datetime import datetime
        return datetime.fromisoformat(iso).timestamp()
    except Exception:
        return 0.0


def _summary(node):
    body = ""
    for name in ("description", "summary", "content"):
        body = _text(node, (name,))
        if body:
            break
    body = re.sub(r"<[^>]+>", " ", body)
    body = re.sub(r"\s+", " ", body).strip()
    return body[:240] + "..." if len(body) > 240 else body


def fetch(url, name):
    """-> (ok, error, items). A failure never raises; the caller keeps old items."""
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml, */*"})
    try:
        with urllib.request.urlopen(req, timeout=25) as resp:
            raw = resp.read(4 * 1024 * 1024)
    except Exception as exc:
        return False, str(exc), []
    try:
        root = ET.fromstring(raw)
    except Exception:
        return False, "not valid XML (is it a feed?)", []

    nodes = [n for n in root.iter() if _local(n.tag) in ("item", "entry")]
    items = []
    for n in nodes:
        if len(items) >= PER_FEED:
            break
        title = _text(n, ("title",))
        if not title:
            continue
        items.append({
            "title": title,
            "link": _link(n),
            "published": _when(n),
            "summary": _summary(n),
            "feed": name,
            "url": url,
        })
    return True, "", items


def update(force=False):
    feeds = read_feeds()
    cache = read_cache()
    by_url = {c.get("url"): c for c in cache if c.get("url")}
    now = time.time()
    changed = False
    for f in feeds:
        url = f["url"]
        old = by_url.get(url)
        if not force and old and (now - float(old.get("fetchedAt") or 0)) < CACHE_SECONDS:
            continue
        ok, err, items = fetch(url, f.get("name") or url)
        if not ok and old:
            items = old.get("items") or []
        by_url[url] = {"url": url, "name": f.get("name") or url, "fetchedAt": now,
                       "error": "" if ok else err, "items": items}
        changed = True
    if changed:
        app.write_json("rss-cache.json", {"feeds": list(by_url.values())})
    return list(by_url.values())


def latest(limit=20):
    cache = update()
    items = []
    for c in cache:
        items.extend(c.get("items") or [])
    items.sort(key=lambda i: float(i.get("published") or 0), reverse=True)
    return items[:max(1, min(100, int(limit or 20)))]


# ---- routes --------------------------------------------------------------

@app.route("GET", "/feeds")
def r_feeds(req):
    return {"ok": True, "feeds": [{"url": f["url"], "name": f.get("name", "")} for f in read_feeds()]}


@app.route("GET", "/latest")
def r_latest(req):
    limit = req.int_arg("limit", 20, 1, 100)
    cache = update()
    rows = [{"url": c.get("url"), "name": c.get("name"), "error": c.get("error", ""),
             "fetchedAt": c.get("fetchedAt", 0)} for c in cache]
    return {"ok": True, "items": latest(limit), "feeds": rows}


@app.route("POST", "/add")
def r_add(req):
    url = str((req.json or {}).get("url", "")).strip()
    if not url.lower().startswith(("http://", "https://")):
        return dict({"ok": False, "error": "url must start http(s)://"}), 400
    name = str((req.json or {}).get("name", "")).strip()
    if not name:
        name = re.sub(r"^https?://", "", url).split("/")[0]
    feeds = read_feeds()
    if not any(f["url"] == url for f in feeds):
        feeds.append({"url": url, "name": name})
        write_feeds(feeds)
    update(force=True)
    return {"ok": True, "feeds": [{"url": f["url"], "name": f.get("name", "")} for f in read_feeds()]}


@app.route("POST", "/remove")
def r_remove(req):
    url = str((req.json or {}).get("url", "")).strip()
    write_feeds([f for f in read_feeds() if f["url"] != url])
    app.write_json("rss-cache.json",
                   {"feeds": [c for c in read_cache() if c.get("url") != url]})
    return {"ok": True, "feeds": [{"url": f["url"], "name": f.get("name", "")} for f in read_feeds()]}


@app.route("POST", "/refresh")
def r_refresh(req):
    update(force=True)
    return {"ok": True, "items": latest(20)}


# ---- tools ---------------------------------------------------------------

@app.tool("rss_latest", policy="allow",
          description="The newest items across the RSS/Atom feeds in the Reading list: feed, title and date.",
          parameters={"type": "object",
                      "properties": {"limit": {"type": "integer", "description": "How many items, 1-50 (default 15)"}},
                      "required": []})
def t_latest(args):
    limit = max(1, min(50, int(args.get("limit") or 15)))
    feeds = read_feeds()
    if not feeds:
        return "No feeds yet. Add one in Apps > Morning Brief > Reading > feeds."
    items = latest(limit)
    if not items:
        return "The feeds have no items (or every fetch failed)."
    lines = []
    for i in items:
        when = ""
        if i.get("published"):
            when = " (" + time.strftime("%Y-%m-%d", time.localtime(float(i["published"]))) + ")"
        lines.append("%s - %s%s" % (i.get("feed") or "", i.get("title") or "", when))
    return "Latest from %d feeds\n%s" % (len(feeds), "\n".join(lines))


@app.tool("rss_add", policy="ask",
          description="Add an RSS or Atom feed to the Reading list (a name is optional; the host is used).",
          parameters={"type": "object",
                      "properties": {"url": {"type": "string", "description": "https feed URL"},
                                     "name": {"type": "string", "description": "Short name for the feed"}},
                      "required": ["url"]})
def t_add(args):
    url = str(args.get("url") or "").strip()
    if not url.lower().startswith(("http://", "https://")):
        return "rss_add needs an http(s) feed URL"
    name = str(args.get("name") or "").strip() or re.sub(r"^https?://", "", url).split("/")[0]
    feeds = read_feeds()
    if any(f["url"] == url for f in feeds):
        return "That feed is already in the list."
    feeds.append({"url": url, "name": name})
    write_feeds(feeds)
    update(force=True)
    return "added %s (%s)" % (name, url)


if __name__ == "__main__":
    app.serve()
