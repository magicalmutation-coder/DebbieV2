"""Watchtower - tell me when a page changes.

The Python port of modules\\watchtower. Same `watches.json` beside the dashboard, same
`/state`, `/add`, `/remove`, `/toggle`, `/check` routes (so the page was reused
unchanged), and the same four tools.

A check is one HTTP GET, stripped of scripts, styles and tags and decoded, then either
the whole text or the first regex match. The value is hashed; when the hash changes the
app appends a row to `jobs\\notices.json` - the same file the agent's `notify` tool
writes, so the toast and the header ticker pick it up without a second notification path.

The loop is a daemon thread every ten seconds (papyapp.every): it only fetches watches
whose interval has expired, so a fifty-watch install costs one request a minute, not
fifty. A slow site delays the next pass, never the page or the other watches.
"""

import hashlib
import html
import json
import os
import re
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("watchtower", version="2.0", label="Watchtower",
          description="Tell me when a page changes: a URL, an optional regex and an interval; a change raises a notice with old and new.")

UA = "papy-watchtower/2.0"
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._ -]{0,40}$")
TAG_RE = re.compile(r"(?is)<(script|style|noscript)[^>]*>.*?</\1>")
ANYTAG_RE = re.compile(r"(?s)<[^>]+>")
SPACE_RE = re.compile(r"\s+")


# ---- files ---------------------------------------------------------------

def base_dir():
    """watches.json and jobs\\notices.json live beside the dashboard, as before."""
    root = (app.root or "").strip()
    return root if root else app.data


def watch_file():
    return os.path.join(base_dir(), "watches.json")


def notices_file():
    root = (app.root or "").strip()
    if root:
        return os.path.join(root, "jobs", "notices.json")
    return os.path.join(app.data, "notices.json")


def read_watches():
    doc = _read_json(watch_file(), {"watches": []})
    watches = doc.get("watches") if isinstance(doc, dict) else None
    return [w for w in (watches or []) if isinstance(w, dict)]


def _read_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return default


def save_watches(rows):
    path = watch_file()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump({"watches": rows}, fh, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def excerpt(text, limit=300):
    t = SPACE_RE.sub(" ", str(text or "")).strip()
    return (t[:limit] + "...") if len(t) > limit else t


# ---- the check -----------------------------------------------------------

def watch_text(watch):
    """-> (ok, value, error). Never raises: a bad site is an answer, not a crash."""
    url = str(watch.get("url") or "").strip()
    if not url:
        return False, "", "no url"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=25) as resp:
            raw = resp.read(4 * 1024 * 1024).decode("utf-8", "replace")
    except Exception as exc:
        return False, "", str(exc)
    t = TAG_RE.sub(" ", raw)
    t = ANYTAG_RE.sub(" ", t)
    t = html.unescape(t)
    t = SPACE_RE.sub(" ", t).strip()
    rx = str(watch.get("regex") or "").strip()
    if rx:
        try:
            m = re.search(rx, t)
        except Exception as exc:
            return False, "", "bad regex: " + str(exc)
        if not m:
            return False, "", "regex did not match"
        t = m.group(1) if m.groups() else m.group(0)
    return True, t, ""


def add_notice(name, old, new):
    path = notices_file()
    rows = _read_json(path, [])
    if not isinstance(rows, list):
        rows = []
    body = "changed"
    if old or new:
        body = excerpt(old) + "  ->  " + excerpt(new)
    rows.append({
        "id": int(time.time() * 1000),
        "at": int(time.time()),
        "title": "Watch: " + name,
        "body": body,
        "kind": "info",
        "urgent": False,
    })
    rows = rows[-50:]
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(rows, fh, ensure_ascii=False, indent=2)
        os.replace(tmp, path)
    except Exception:
        pass


def check_one(rows, watch):
    ok, value, error = watch_text(watch)
    watch["lastAt"] = int(time.time())
    if not ok:
        watch["lastStatus"] = "error"
        watch["lastError"] = error
    else:
        digest = hashlib.sha256(value.encode("utf-8")).hexdigest()
        previous = str(watch.get("lastHash") or "")
        if previous and digest != previous:
            add_notice(str(watch.get("name") or ""), str(watch.get("lastValue") or ""), value)
            watch["lastStatus"] = "changed"
        elif not previous:
            watch["lastStatus"] = "first"
        else:
            watch["lastStatus"] = "same"
        watch["lastHash"] = digest
        watch["lastValue"] = excerpt(value)
        watch["lastError"] = ""
    save_watches(rows)
    return ok, value, error


def find(rows, name):
    key = str(name or "").strip().lower()
    for w in rows:
        if str(w.get("name") or "").strip().lower() == key:
            return w
    return None


def view(rows):
    return [{
        "name": str(w.get("name") or ""),
        "url": str(w.get("url") or ""),
        "regex": str(w.get("regex") or ""),
        "every_minutes": int(w.get("every_minutes") or 60),
        "enabled": bool(w.get("enabled")),
        "lastAt": float(w.get("lastAt") or 0),
        "lastStatus": str(w.get("lastStatus") or ""),
        "lastValue": str(w.get("lastValue") or ""),
        "lastError": str(w.get("lastError") or ""),
        "running": False,
    } for w in rows]


def due_pass():
    """What the ten-second loop runs: only the watches whose interval has expired."""
    rows = read_watches()
    now = int(time.time())
    for w in rows:
        if not w.get("enabled"):
            continue
        every = max(1, int(w.get("every_minutes") or 60)) * 60
        if (now - float(w.get("lastAt") or 0)) < every:
            continue
        check_one(rows, w)


app.every(10, due_pass)


# ---- routes --------------------------------------------------------------

@app.route("GET", "/state")
def r_state(req):
    rows = read_watches()
    return {"ok": True, "watches": view(rows), "loop": "python-thread"}


@app.route("POST", "/add")
def r_add(req):
    name = str((req.json or {}).get("name", "")).strip()
    url = str((req.json or {}).get("url", "")).strip()
    if not name or not url:
        return {"ok": False, "error": "name and url are required"}, 400
    if not NAME_RE.match(name):
        return {"ok": False, "error": "name: letters, digits, dot, dash, underscore or space"}, 400
    rows = read_watches()
    if find(rows, name):
        return {"ok": False, "error": "that name already exists"}, 409
    every = max(1, min(10080, int((req.json or {}).get("every_minutes") or 60)))
    w = {"name": name, "url": url, "regex": str((req.json or {}).get("regex", "")).strip(),
         "every_minutes": every, "enabled": True, "lastAt": 0, "lastHash": "",
         "lastValue": "", "lastStatus": "", "lastError": ""}
    rows.append(w)
    save_watches(rows)
    ok, value, error = check_one(rows, w)
    return {"ok": ok, "watched": w["name"], "value": value if ok else "", "error": "" if ok else error}


@app.route("POST", "/remove")
def r_remove(req):
    name = str((req.json or {}).get("name", "")).strip().lower()
    rows = read_watches()
    keep = [w for w in rows if str(w.get("name") or "").strip().lower() != name]
    save_watches(keep)
    return {"ok": True, "watches": view(keep)}


@app.route("POST", "/toggle")
def r_toggle(req):
    name = str((req.json or {}).get("name", "")).strip()
    on = bool((req.json or {}).get("enabled", True))
    rows = read_watches()
    w = find(rows, name)
    if not w:
        return {"ok": False, "error": "no such watch"}, 404
    w["enabled"] = on
    save_watches(rows)
    return {"ok": True, "watches": view(rows)}


@app.route("POST", "/check")
def r_check(req):
    name = str((req.json or {}).get("name", "")).strip()
    rows = read_watches()
    if not name:
        for w in rows:
            check_one(rows, w)
        return {"ok": True, "watches": view(rows)}
    w = find(rows, name)
    if not w:
        return {"ok": False, "error": "no such watch"}, 404
    ok, value, error = check_one(rows, w)
    return {"ok": ok, "value": value if ok else "", "error": "" if ok else error, "watches": view(rows)}


# ---- tools ---------------------------------------------------------------

@app.tool("watch_list", policy="allow",
          description="The pages being watched, their interval, and the last value or error.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_list(args):
    rows = read_watches()
    if not rows:
        return "No watches yet. Add one with watch_add."
    lines = []
    for w in rows:
        v = str(w.get("lastValue") or "")
        if len(v) > 80:
            v = v[:80] + "..."
        state = str(w.get("lastStatus") or "")
        lines.append("%s - every %sm, %s%s%s" % (
            w.get("name"), int(w.get("every_minutes") or 60), "on" if w.get("enabled") else "off",
            (", " + state) if state else "", (": " + v) if v else ""))
    return "Watches:\n" + "\n".join(lines)


@app.tool("watch_check", policy="allow",
          description="Fetch a watch now (all of them if no name is given), update the stored value, and report it. Also the way to re-baseline after an expected change.",
          parameters={"type": "object",
                      "properties": {"name": {"type": "string", "description": "Optional watch name"}},
                      "required": []})
def t_check(args):
    name = str(args.get("name") or "").strip()
    rows = read_watches()
    if not rows:
        return "No watches."
    if not name:
        for w in rows:
            check_one(rows, w)
        return "Checked every watch."
    w = find(rows, name)
    if not w:
        return 'No watch named "%s"' % name
    ok, value, error = check_one(rows, w)
    if not ok:
        return "watch_check: " + error
    return "%s now: %s" % (w.get("name"), excerpt(value))


@app.tool("watch_add", policy="ask",
          description="Add a page watch. It fetches now to baseline, then checks every_minutes and raises a notice when the text (or the regex match) changes.",
          parameters={"type": "object",
                      "properties": {
                          "name": {"type": "string", "description": "Short unique name, e.g. bin day"},
                          "url": {"type": "string", "description": "Page to fetch"},
                          "regex": {"type": "string", "description": "Optional regex; first match (or first capture group) is the value compared"},
                          "every_minutes": {"type": "integer", "description": "How often to check, 1-10080 (default 60)"}},
                      "required": ["name", "url"]})
def t_add(args):
    name = str(args.get("name") or "").strip()
    url = str(args.get("url") or "").strip()
    if not name or not url:
        return "watch_add needs name and url"
    if not NAME_RE.match(name):
        return "watch_add: the name must be letters, digits, dot, dash, underscore or space"
    rows = read_watches()
    if find(rows, name):
        return 'A watch named "%s" already exists.' % name
    every = max(1, min(10080, int(args.get("every_minutes") or 60)))
    w = {"name": name, "url": url, "regex": str(args.get("regex") or "").strip(),
         "every_minutes": every, "enabled": True, "lastAt": 0, "lastHash": "",
         "lastValue": "", "lastStatus": "", "lastError": ""}
    rows.append(w)
    save_watches(rows)
    ok, value, error = check_one(rows, w)
    if not ok:
        return "watch_add: saved, but the first check failed: " + error
    return 'watch_add: "%s" saved and baselined at %s' % (name, excerpt(value))


@app.tool("watch_remove", policy="ask",
          description="Remove a watch by name.",
          parameters={"type": "object",
                      "properties": {"name": {"type": "string", "description": "Watch name"}},
                      "required": ["name"]})
def t_remove(args):
    name = str(args.get("name") or "").strip()
    if not name:
        return "watch_remove needs name"
    rows = read_watches()
    keep = [w for w in rows if str(w.get("name") or "").strip().lower() != name.lower()]
    if len(keep) == len(rows):
        return 'No watch named "%s"' % name
    save_watches(keep)
    return 'removed watch "%s"' % name


if __name__ == "__main__":
    app.serve()
