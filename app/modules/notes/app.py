"""Notes - a small markdown notebook the agent and the operator both write to.

The Python port of modules\\notes\\notes.psm1: four agent tools and the four routes
the Notes tab already calls. Notes are plain .md files in `notes\\` under the app
root, so they stay the operator's files rather than something locked in an app.
"""

import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App, json_response

app = App("notes", version="1.1", label="Notes",
          description="A small markdown notebook: list, read, write and append notes, and search them.")


def root_dir():
    return (app.root or "").strip() or app.data


def notes_root():
    folder = os.path.join(root_dir(), "notes")
    os.makedirs(folder, exist_ok=True)
    return folder


def note_slug(name, title=""):
    """A filename, not a path: lowercase, digits, dot, dash, underscore only."""
    import datetime
    raw = str(name or "")
    if not raw.strip():
        raw = str(title or "")
    slug = re.sub(r"[^a-z0-9._-]+", "-", raw.lower()).strip("-.")
    if not slug:
        slug = "note-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    if len(slug) > 60:
        slug = slug[:60].rstrip("-.")
    return slug


def note_path(slug):
    return os.path.join(notes_root(), note_slug(slug) + ".md")


def note_files():
    folder = notes_root()
    files = [os.path.join(folder, f) for f in os.listdir(folder)
             if f.lower().endswith(".md") and os.path.isfile(os.path.join(folder, f))]
    files.sort(key=lambda p: os.path.getmtime(p), reverse=True)
    return files


def note_title(path, fallback):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            first = f.readline().strip("\r\n")
        m = re.match(r"^#\s+(.+)$", first)
        if m:
            return m.group(1).strip()
    except Exception:
        pass
    return fallback


def clip_note(text, cap=20000):
    if not text:
        return ""
    if len(text) <= cap:
        return text
    return text[:cap] + "\n... [note is longer; open it in the notebook panel] ..."


def kb(n):
    return format(round(n / 1024.0, 1), "g") + " KB"


@app.tool("note_list", policy="allow",
          description="List the notes in the notebook, newest first. Use it before note_read so you know which note exists.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_note_list(args):
    files = note_files()
    if not files:
        return "the notebook is empty"
    lines = []
    for path in files:
        slug = os.path.splitext(os.path.basename(path))[0]
        lines.append("%s  %s  %s" % (slug, note_title(path, slug), kb(os.path.getsize(path))))
    return "\n".join(lines) + "\n\nread one with note_read {slug}"


@app.tool("note_read", policy="allow",
          description="Read one note by its slug.",
          parameters={"type": "object", "properties": {
              "slug": {"type": "string", "description": "Note slug from note_list"},
          }, "required": ["slug"]})
def t_note_read(args):
    slug = str(args.get("slug") or "")
    path = note_path(slug)
    if not os.path.isfile(path):
        slugs = [os.path.splitext(os.path.basename(p))[0] for p in note_files()]
        return "no note '%s'. Available: %s" % (slug, ", ".join(slugs) if slugs else "none")
    with open(path, "r", encoding="utf-8-sig") as f:
        return clip_note(f.read())


@app.tool("note_write", policy="allow",
          description="Create or overwrite a markdown note. Use the first line \"# Title\" so it lists with a readable name. This is for durable notes, not for scratch files.",
          parameters={"type": "object", "properties": {
              "slug": {"type": "string", "description": "Short name; becomes the filename"},
              "text": {"type": "string", "description": "Full markdown content"},
          }, "required": ["slug", "text"]})
def t_note_write(args):
    slug = note_slug(str(args.get("slug") or ""))
    text = str(args.get("text") or "")
    if not text.strip():
        return "text is empty; nothing written"
    path = note_path(slug)
    existed = os.path.isfile(path)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return "%s note '%s' (%d chars)" % ("updated" if existed else "created", slug, len(text))


@app.tool("note_append", policy="allow",
          description="Add a paragraph to the end of an existing note, keeping what is there.",
          parameters={"type": "object", "properties": {
              "slug": {"type": "string", "description": "Note slug"},
              "text": {"type": "string", "description": "Markdown to append"},
          }, "required": ["slug", "text"]})
def t_note_append(args):
    import datetime
    slug = note_slug(str(args.get("slug") or ""))
    path = note_path(slug)
    text = str(args.get("text") or "")
    if not text.strip():
        return "text is empty; nothing appended"
    stamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
    block = "\n\n---\n\n_%s_\n\n%s\n" % (stamp, text.rstrip())
    with open(path, "a", encoding="utf-8", newline="\n") as f:
        f.write(block)
    # Same check as the PowerShell original (after the append, so it is never true).
    return "appended to '%s'%s" % (slug, "" if os.path.isfile(path) else " (created)")


@app.route("GET", "/list")
def r_list(req):
    q = (req.arg("q") or "").strip()
    rows = []
    for path in note_files():
        slug = os.path.splitext(os.path.basename(path))[0]
        title = note_title(path, slug)
        snippet = ""
        if q:
            hit = q.lower() in slug.lower() or q.lower() in title.lower()
            if not hit:
                try:
                    with open(path, "r", encoding="utf-8-sig") as f:
                        text = f.read()
                except Exception:
                    text = ""
                idx = text.lower().find(q.lower())
                if idx < 0:
                    continue
                start = max(0, idx - 40)
                snippet = re.sub(r"\s+", " ", text[start:start + 120]).strip()
        rows.append({"slug": slug, "title": title, "bytes": os.path.getsize(path),
                     "updated": int(os.path.getmtime(path)), "snippet": snippet})
    rows.sort(key=lambda r: r["updated"], reverse=True)
    return json_response({"ok": True, "query": q, "notes": rows})


@app.route("GET", "/read")
def r_read(req):
    slug = req.arg("slug") or ""
    if not slug:
        return json_response({"ok": False, "error": "slug is required"}, 400)
    path = note_path(slug)
    if not os.path.isfile(path):
        return json_response({"ok": False, "error": "no such note"}, 404)
    with open(path, "r", encoding="utf-8-sig") as f:
        text = f.read()
    return json_response({"ok": True, "slug": os.path.splitext(os.path.basename(path))[0], "text": text})


@app.route("POST", "/write")
def r_write(req):
    body = req.json or {}
    slug = str(body.get("slug") or "")
    text = str(body.get("text") or "")
    if not slug.strip():
        return json_response({"ok": False, "error": "slug is required"}, 400)
    path = note_path(slug)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    return json_response({"ok": True, "slug": os.path.splitext(os.path.basename(path))[0], "bytes": len(text)})


@app.route("POST", "/delete")
def r_delete(req):
    body = req.json or {}
    slug = str(body.get("slug") or "")
    path = note_path(slug)
    if os.path.isfile(path):
        # Never destroy: move it to the app's own trash folder.
        trash = os.path.join(root_dir(), "workspace", ".trash", "notes")
        os.makedirs(trash, exist_ok=True)
        dest = os.path.join(trash, os.path.basename(path))
        if os.path.exists(dest):
            os.replace(path, dest)
        else:
            os.replace(path, dest)
    return json_response({"ok": True})


if __name__ == "__main__":
    app.serve()
