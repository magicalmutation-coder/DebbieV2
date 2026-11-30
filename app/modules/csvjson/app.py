"""CSV <-> JSON - the two formats a model is asked about most and can least
reliably hand-format.

The Python port of modules\\csvjson\\csvjson.psm1. Both tools stay inside the
agent workspace: a conversion reads and writes files, so neither side may walk
out of it. Same tool names, same result sentences, same first-seen column order.
"""

import csv
import io
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("csvjson", version="1.1", label="CSV / JSON",
          description="Convert a CSV file to a JSON array, or a JSON array of flat objects to CSV, inside the workspace.")


def workspace():
    """The agent's workspace, which is where these tools are allowed to read/write."""
    root = (app.root or "").strip() or app.data
    return os.path.join(root, "workspace")


def resolve(path, must_exist=False):
    path = str(path or "").strip()
    if not path:
        raise ValueError("a path is required")
    root = os.path.realpath(workspace())
    full = os.path.realpath(path if os.path.isabs(path) else os.path.join(root, path))
    if full != root and not full.startswith(root + os.sep):
        raise ValueError("path is outside the workspace: " + path)
    if must_exist and not os.path.isfile(full):
        raise ValueError("not found: " + path)
    return full


def relpath(full):
    root = os.path.realpath(workspace())
    full = os.path.realpath(full)
    if len(full) <= len(root):
        return full
    return os.path.relpath(full, root)


def flatten(value):
    """A cell CSV can hold. Nested values become compact JSON, not [object Object]."""
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return value
    if isinstance(value, (int, float)):
        return str(value)
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def write_out(dest, text):
    full = resolve(dest)
    parent = os.path.dirname(full)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent, exist_ok=True)
    with open(full, "w", encoding="utf-8", newline="") as f:
        f.write(text)
    return "wrote " + relpath(full)


@app.tool("csv_to_json", policy="allow",
          description="Read a CSV file and return it as a JSON array of objects (or write the JSON to a file). Header row is the first line. Reports the row count and a short preview.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": "CSV file, relative to workspace\\"},
              "out": {"type": "string", "description": "Write the JSON here instead of returning it (optional)"},
              "delimiter": {"type": "string", "description": "Field delimiter, default a comma"},
              "limit": {"type": "integer", "description": "Rows to convert, default all; useful for a huge file"},
          }, "required": ["path"]})
def t_csv_to_json(args):
    path = str(args.get("path") or "").strip()
    out = str(args.get("out") or "").strip()
    delimiter = str(args.get("delimiter") or ",")
    if not path:
        return "csv_to_json needs path"
    if len(delimiter) != 1:
        return "delimiter must be one character"
    try:
        src = resolve(path, must_exist=True)
        with open(src, "r", encoding="utf-8-sig", newline="") as f:
            rows = list(csv.DictReader(f, delimiter=delimiter))
        limit = args.get("limit")
        if limit:
            rows = rows[:max(1, int(limit))]
        if not rows:
            return "the CSV has a header but no rows"
        text = json.dumps(rows, ensure_ascii=False, indent=2).replace("\n", "\r\n")
        if out:
            return write_out(out, text).replace("wrote ", "wrote %d row(s) as JSON to " % len(rows))
        preview = json.dumps(rows[:3], ensure_ascii=False, indent=2).replace("\n", "\r\n")
        result = "%d row(s):\n%s" % (len(rows), preview)
        if len(rows) > 3:
            result += "\n...(3 of %d shown; pass out= to get the whole file)" % len(rows)
        return result
    except Exception as exc:
        return "csv_to_json: " + str(exc)


@app.tool("json_to_csv", policy="allow",
          description="Read a JSON array of flat objects and write it as CSV (or return the CSV text). Columns are the union of the objects' keys, in first-seen order; a nested value is written as compact JSON rather than [object Object].",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": "JSON file, relative to workspace\\"},
              "out": {"type": "string", "description": "Write the CSV here instead of returning it (optional)"},
              "column": {"type": "string", "description": "Only this property, optional (repeats per row)"},
              "limit": {"type": "integer", "description": "Rows to convert, default all"},
          }, "required": ["path"]})
def t_json_to_csv(args):
    path = str(args.get("path") or "").strip()
    out = str(args.get("out") or "").strip()
    column = str(args.get("column") or "").strip()
    if not path:
        return "json_to_csv needs path"
    try:
        src = resolve(path, must_exist=True)
        with open(src, "r", encoding="utf-8-sig") as f:
            data = json.load(f)
        if not isinstance(data, list):
            data = [data]
        if not data:
            return "the JSON file is an empty array"
        limit = args.get("limit")
        if limit:
            data = data[:max(1, int(limit))]

        if column:
            cols = [column]
            rows = [{column: flatten(o.get(column)) if isinstance(o, dict) else ""} for o in data]
        else:
            cols = []
            for obj in data:
                if not isinstance(obj, dict):
                    continue
                for key in obj:
                    if key not in cols:
                        cols.append(key)
            if not cols:
                return "the JSON has no object properties to make columns from (is it an array of scalars?)"
            rows = [{c: flatten(obj.get(c)) if isinstance(obj, dict) else "" for c in cols} for obj in data]

        buf = io.StringIO(newline="")
        writer = csv.DictWriter(buf, fieldnames=cols, lineterminator="\r\n", quoting=csv.QUOTE_ALL)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)
        lines = buf.getvalue().split("\r\n")
        if lines and lines[-1] == "":
            lines = lines[:-1]
        text = "\r\n".join(lines) + "\r\n"

        if out:
            return write_out(out, text).replace("wrote ", "wrote %d row(s) as CSV to " % len(rows))
        preview = lines[:4]
        result = "%d row(s):\n%s" % (len(rows), "\n".join(preview))
        if len(lines) > 4:
            result += "\n...(4 of %d lines shown; pass out= to get the whole file)" % len(lines)
        return result
    except Exception as exc:
        return "json_to_csv: " + str(exc)


if __name__ == "__main__":
    app.serve()
