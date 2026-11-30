"""Daybook - one markdown file per day.

The Python port of modules\\daybook. Same files in the same place (daybook\\YYYY-MM-DD.md,
beside the dashboard, not in a database), same three routes, same three tools, and the
same page - it asks for absolute /api/modules/daybook/... URLs, which the dashboard
proxies here, so nothing in the HTML had to change.

Deliberately plain: grep works, a backup of the folder is the diary, and the only write
is a save. The page's "draft the day" button is dashboard-side (it reads runs, notes and
memories and asks the agent to write an entry), so this app never invents text.
"""

import datetime
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("daybook", version="2.0", label="Daybook",
          description="A page per day: your own lines, saved as markdown beside the dashboard.")

MAX_CHARS = 100000
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def day_root():
    """The dashboard folder when mounted, so daybook\\*.md stay exactly where they are."""
    root = (app.root or "").strip()
    if root:
        return os.path.join(root, "daybook")
    return os.path.join(app.data, "daybook")


def day_path(date):
    d = str(date or "").strip()
    if not DATE_RE.match(d):
        return ""
    try:
        datetime.datetime.strptime(d, "%Y-%m-%d")
    except ValueError:
        return ""
    return os.path.join(day_root(), d + ".md")


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()
    except Exception:
        return ""


def write_text(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    os.replace(tmp, path)


def day_list():
    root = day_root()
    if not os.path.isdir(root):
        return []
    out = []
    for name in sorted(os.listdir(root), reverse=True):
        if not name.lower().endswith(".md"):
            continue
        stem = name[:-3]
        if not DATE_RE.match(stem):
            continue
        path = os.path.join(root, name)
        try:
            stat = os.stat(path)
        except OSError:
            continue
        text = read_text(path)
        first = ""
        for line in text.replace("\r\n", "\n").split("\n"):
            if line.strip():
                first = line.strip()
                break
        out.append({
            "date": stem,
            "title": first or "(empty)",
            "bytes": int(stat.st_size),
            "updated": float(int(stat.st_mtime)),
        })
    return out


# ---- routes --------------------------------------------------------------

@app.route("GET", "/list")
def r_list(req):
    return {"ok": True, "root": day_root(), "days": day_list()}


@app.route("GET", "/entry")
def r_entry(req):
    date = req.arg("date")
    path = day_path(date)
    if not path:
        return {"ok": False, "error": "date must be YYYY-MM-DD"}, 400
    return {"ok": True, "date": date, "text": read_text(path) if os.path.exists(path) else ""}


@app.route("POST", "/save")
def r_save(req):
    date = str((req.json or {}).get("date", ""))
    path = day_path(date)
    if not path:
        return {"ok": False, "error": "date must be YYYY-MM-DD"}, 400
    text = str((req.json or {}).get("text", ""))
    if len(text) > MAX_CHARS:
        return {"ok": False, "error": "too long for a day (100k max)"}, 413
    try:
        write_text(path, text)
    except Exception as exc:
        return {"ok": False, "error": str(exc)}, 500
    return {"ok": True, "date": date, "bytes": len(text)}


# ---- tools ---------------------------------------------------------------

@app.tool("daybook_list", policy="allow",
          description="The daybook entries (newest first) with the first line of each. One file per day under daybook\\. Use it before claiming what was written on a day.",
          parameters={"type": "object",
                      "properties": {"limit": {"type": "integer", "description": "How many, 1-200 (default 30)"}},
                      "required": []})
def t_list(args):
    rows = day_list()
    if not rows:
        return "No daybook entries yet in " + day_root()
    n = max(1, min(200, int(args.get("limit") or 30)))
    return "Daybook\n" + "\n".join("%s - %s" % (r["date"], r["title"]) for r in rows[:n])


@app.tool("daybook_read", policy="allow",
          description="Read one daybook entry by date (YYYY-MM-DD).",
          parameters={"type": "object",
                      "properties": {"date": {"type": "string", "description": "YYYY-MM-DD"}},
                      "required": ["date"]})
def t_read(args):
    date = str(args.get("date") or "")
    path = day_path(date)
    if not path:
        return "daybook_read needs a date as YYYY-MM-DD"
    if not os.path.exists(path):
        return "No entry for " + date
    return read_text(path)


@app.tool("daybook_write", policy="ask",
          description="Create or replace a daybook entry for a date. This overwrites that day, so read it first if it exists.",
          parameters={"type": "object",
                      "properties": {"date": {"type": "string", "description": "YYYY-MM-DD"},
                                     "text": {"type": "string", "description": "The entry, markdown"}},
                      "required": ["date", "text"]})
def t_write(args):
    date = str(args.get("date") or "")
    path = day_path(date)
    if not path:
        return "daybook_write needs a date as YYYY-MM-DD"
    text = str(args.get("text") or "")
    if len(text) > MAX_CHARS:
        return "daybook_write: that is too long for a day (100k characters max)"
    try:
        write_text(path, text)
    except Exception as exc:
        return "daybook_write: " + str(exc)
    return "saved %s (%d characters)" % (date, len(text))


if __name__ == "__main__":
    app.serve()
