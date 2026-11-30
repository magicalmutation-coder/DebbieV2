"""Text & JSON - two utilities a coding agent reaches for constantly.

The Python port of modules\\devutils\\devutils.psm1: json_query digs a value out
of JSON by dotted path, and diff_text shows a unified diff of two files. The diff
still shells out to git (with the same flags), so the output is identical to the
PowerShell original rather than merely similar; the fallback when git is absent is
the same "which lines differ" answer, not an aligned patch.
"""

import json
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("devutils", version="1.1", label="Text & JSON",
          description="json_query pulls one value out of JSON by dotted path; diff_text shows a unified diff of two text files.")


def workspace():
    root = (app.root or "").strip() or app.data
    return os.path.join(root, "workspace")


def resolve(path):
    """Relative paths start in the workspace. Absolute paths are allowed, as before."""
    path = str(path or "")
    if os.path.isabs(path):
        return path
    return os.path.join(workspace(), path)


def type_name(value):
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "a boolean"
    if isinstance(value, (int, float)):
        return "a number"
    if isinstance(value, str):
        return "a string"
    if isinstance(value, list):
        return "a list"
    if isinstance(value, dict):
        return "an object"
    return "a " + type(value).__name__


def json_at_path(doc, query):
    """Walk a dotted path. Errors name what is available, so a model can correct itself."""
    if not query or query == "$":
        return doc
    current = doc
    for part in query.split("."):
        if part == "":
            continue
        for m in re.finditer(r"^([^\[\]]*)|\[(-?\d+)\]", part):
            key = m.group(1)
            if key:
                if isinstance(current, dict):
                    if key not in current:
                        raise ValueError('no key "%s"; available: %s' % (key, ", ".join(list(current.keys())[:12])))
                    current = current[key]
                else:
                    raise ValueError('cannot read "%s": the current value is %s' % (key, type_name(current)))
            if m.group(2) is not None:
                idx = int(m.group(2))
                if not isinstance(current, list):
                    raise ValueError("cannot index [%d]: the current value is %s" % (idx, type_name(current)))
                raw = m.group(2)
                if idx < 0:
                    idx = len(current) + idx
                if idx < 0 or idx >= len(current):
                    raise ValueError("index [%s] is out of range; the list has %d item(s)" % (raw, len(current)))
                current = current[idx]
    return current


def json_text(value):
    """ConvertTo-Json's shape: 2-space indent, CRLF, no ASCII escaping."""
    return json.dumps(value, ensure_ascii=False, indent=2).replace("\n", "\r\n")


@app.tool("json_query", policy="allow",
          description="Read a JSON file or string and return one value by dotted path: users[0].name, config.server.port, items[-1].id. Returns the value as JSON, or a clear \"not found\" naming the keys that do exist. Relative paths start in the workspace.",
          parameters={"type": "object", "properties": {
              "query": {"type": "string", "description": "Dotted path, e.g. users[0].name (empty or $ for the whole document)"},
              "path": {"type": "string", "description": "JSON file, relative to workspace\\"},
              "json": {"type": "string", "description": "Inline JSON instead of a file"},
          }, "required": ["query"]})
def t_json_query(args):
    query = str(args.get("query") or "").strip()
    if not query:
        return 'json_query needs a query, e.g. users[0].name (or $ for the whole document)'

    inline = args.get("json")
    if inline:
        raw = str(inline)
    elif args.get("path"):
        path = resolve(args.get("path"))
        if not os.path.isfile(path):
            return "json_query: no such file: " + str(args.get("path"))
        try:
            with open(path, "r", encoding="utf-8-sig") as f:
                raw = f.read()
        except Exception as exc:
            return "json_query: could not read %s: %s" % (args.get("path"), exc)
    else:
        return "json_query needs path or json"

    try:
        doc = json.loads(raw)
    except Exception as exc:
        return "json_query: that is not valid JSON: " + str(exc)

    try:
        value = json_at_path(doc, query)
    except Exception as exc:
        return "json_query: " + str(exc)

    if value is None:
        return query + " = null"
    if isinstance(value, bool):
        return "True" if value else "False"
    if isinstance(value, str):
        return value
    if isinstance(value, (int, float)):
        return str(value)
    return json_text(value)


@app.tool("diff_text", policy="allow",
          description="Unified diff of two text files (3 lines of context by default). Reports \"no differences\" rather than an empty answer, and falls back to a line-by-line comparison if git is not installed. Relative paths start in the workspace.",
          parameters={"type": "object", "properties": {
              "a": {"type": "string", "description": "First file (the \"before\")"},
              "b": {"type": "string", "description": "Second file (the \"after\")"},
              "context": {"type": "integer", "description": "Context lines, default 3"},
          }, "required": ["a", "b"]})
def t_diff_text(args):
    a_arg = str(args.get("a") or "")
    b_arg = str(args.get("b") or "")
    if not a_arg or not b_arg:
        return "diff_text needs a and b (two files)"
    a_path = resolve(a_arg)
    b_path = resolve(b_arg)
    if not os.path.isfile(a_path):
        return "diff_text: no such file: " + a_arg
    if not os.path.isfile(b_path):
        return "diff_text: no such file: " + b_arg

    context = 3
    if args.get("context"):
        context = min(20, max(0, int(args.get("context"))))

    import shutil
    git = shutil.which("git")
    if git:
        try:
            r = subprocess.run([git, "diff", "--no-index", "--unified=%d" % context, "--", a_path, b_path],
                               capture_output=True, text=True, timeout=30)
            out = r.stdout or ""
            err = (r.stderr or "").strip()
        except Exception as exc:
            return "diff_text: git said: " + str(exc)
        if not out.strip():
            if err:
                return "diff_text: git said: " + err
            return "no differences between " + a_arg + " and " + b_arg
        if len(out) > 12000:
            out = out[:12000] + "\n... (diff truncated)"
        return out.rstrip()

    # No git: name the lines that differ. Same answer as Compare-Object (which is a
    # set difference, not an aligned patch) - order and alignment are not claimed.
    try:
        with open(a_path, "r", encoding="utf-8-sig") as f:
            al = f.read().splitlines()
        with open(b_path, "r", encoding="utf-8-sig") as f:
            bl = f.read().splitlines()
    except Exception as exc:
        return "diff_text: could not read a file: " + str(exc)
    only_a = [line for line in al if line not in bl]
    only_b = [line for line in bl if line not in al]
    if not only_a and not only_b:
        return "no differences between " + a_arg + " and " + b_arg
    lines = ["line comparison (git is not installed)"]
    lines += ["- " + line for line in only_a]
    lines += ["+ " + line for line in only_b]
    return "\n".join(lines[:400])


if __name__ == "__main__":
    app.serve()
