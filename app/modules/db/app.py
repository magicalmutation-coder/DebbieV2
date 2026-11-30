"""SQLite - read-only inspection of a database, for the agent.

The Python port of modules\\db\\db.psm1. The PowerShell version shelled out to the
vendored sqlite3.exe because it had one; Python has sqlite3 in the standard library,
so the file is opened with mode=ro in the connection string instead. The guards are
the same two: the statement must start with SELECT/WITH/PRAGMA/EXPLAIN, and a second
statement after a semicolon is refused. Writes are impossible because the connection
itself is read-only.

One deliberate difference, written down: a BLOB is rendered as "<blob N bytes>"
rather than the raw bytes sqlite3.exe emits into its JSON, which is not valid UTF-8
and would corrupt the answer.
"""

import os
import re
import sqlite3
import sys
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("db", version="1.1", label="SQLite",
          description="Read-only SQLite: list tables and columns, or run one SELECT/PRAGMA/EXPLAIN.")


def workspace():
    root = (app.root or "").strip() or app.data
    return os.path.join(root, "workspace")


def app_root():
    return (app.root or "").strip() or app.data


def resolve_db(path):
    """Inside the workspace or the app folder, and it has to exist."""
    path = str(path or "").strip()
    if not path:
        raise ValueError("a database path is required")
    full = path if os.path.isabs(path) else os.path.join(workspace(), path)
    full = os.path.abspath(full)
    allowed = False
    for base in (workspace(), app_root()):
        b = os.path.abspath(base).rstrip("\\/")
        if full.lower() == b.lower() or full.lower().startswith((b + os.sep).lower()):
            allowed = True
            break
    if not allowed:
        raise ValueError("database path is outside the workspace and the app folder: " + path)
    if not os.path.isfile(full):
        raise ValueError("no such database: " + path)
    return full


def connect(path):
    """Read-only, with the same 5-second busy timeout the CLI was given."""
    uri = "file:" + urllib.parse.quote(path.replace("\\", "/"), safe="/:") + "?mode=ro"
    return sqlite3.connect(uri, uri=True, timeout=5.0)


def cell(value):
    if value is None:
        return ""
    if isinstance(value, bytes):
        return "<blob %d bytes>" % len(value)
    return str(value)


def format_rows(columns, rows, max_rows=50, max_cols=20):
    if not columns:
        return "(rows have no columns)"
    cols = list(columns)[:max_cols]
    rendered = []
    for row in rows[:max_rows]:
        rendered.append([cell(v) for v in row][:max_cols])
    if not rows:
        return "(no rows)"

    widths = [len(c) for c in cols]
    for r in rendered:
        for i, s in enumerate(r):
            if len(s) > 60:
                s = s[:57] + "..."
                r[i] = s
            if len(s) > widths[i]:
                widths[i] = len(s)

    lines = ["  ".join(c.ljust(widths[i]) for i, c in enumerate(cols))]
    lines.append("  ".join("-" * w for w in widths))
    for r in rendered:
        lines.append("  ".join(r[i].ljust(widths[i]) for i in range(len(cols))))
    if len(rows) > max_rows:
        lines.append("... %d more row(s)" % (len(rows) - max_rows))
    return "\n".join(lines)


def quote_ident(name):
    return '"' + str(name).replace('"', '""') + '"'


@app.tool("sqlite_tables", policy="allow",
          description="List the tables in a SQLite database with their columns and row counts. Read-only. Relative paths start in the workspace, so the app's own databases are ..\\jobs\\runs.db and ..\\jobs\\memories.db; the app folder is also allowed.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": "Database file, relative to workspace\\ or a path inside the app folder"},
          }, "required": ["path"]})
def t_sqlite_tables(args):
    try:
        db_path = resolve_db(args.get("path"))
    except Exception as exc:
        return "sqlite_tables: " + str(exc)

    try:
        conn = connect(db_path)
        try:
            cur = conn.cursor()
            names = [r[0] for r in cur.execute(
                "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name")]
            if not names:
                return os.path.basename(db_path) + ": no tables"
            out = [os.path.basename(db_path) + ": %d table(s)/view(s)" % len(names)]
            for name in names:
                count = "?"
                try:
                    row = cur.execute("SELECT count(*) AS n FROM " + quote_ident(name)).fetchone()
                    count = str(row[0])
                except Exception:
                    pass
                cols = []
                try:
                    for info in cur.execute("PRAGMA table_info(" + quote_ident(name) + ")"):
                        # cid, name, type, notnull, dflt_value, pk
                        cols.append(str(info[1]) + ":" + str(info[2]))
                except Exception:
                    pass
                out.append("  %s  (%s rows)" % (name, count))
                if cols:
                    out.append("    " + ", ".join(cols))
            return "\n".join(out)
        finally:
            conn.close()
    except Exception as exc:
        return "sqlite_tables: " + str(exc)


@app.tool("sqlite_query", policy="allow",
          description="Run one read-only SQL statement (SELECT, WITH, PRAGMA or EXPLAIN) against a SQLite database and return the rows as a text table, or as JSON with json:true. Writes, schema changes and ATTACH are refused, and the file is opened read-only.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": "Database file"},
              "sql": {"type": "string", "description": "One SELECT/WITH/PRAGMA/EXPLAIN statement"},
              "limit": {"type": "integer", "description": "Rows to return, default 50, max 200"},
              "json": {"type": "boolean", "description": "Return raw JSON rows instead of a table"},
          }, "required": ["path", "sql"]})
def t_sqlite_query(args):
    sql = str(args.get("sql") or "")
    if not sql.strip():
        return "sqlite_query needs sql"

    trim = sql.strip()
    if not re.match(r"(?i)^(select|with|pragma|explain)\b", trim):
        return "sqlite_query is read-only: the statement must start with SELECT, WITH, PRAGMA or EXPLAIN"
    # One statement only: a semicolon followed by anything but whitespace is a
    # second statement, which is how a "read" becomes a write.
    if re.search(r";[\s\S]*\S", trim):
        return 'sqlite_query takes one statement; a second statement after ";" is refused'

    limit = 50
    if args.get("limit"):
        limit = min(200, max(1, int(args.get("limit"))))
    as_json = bool(args.get("json"))

    try:
        db_path = resolve_db(args.get("path"))
    except Exception as exc:
        return "sqlite_query: " + str(exc)

    try:
        conn = connect(db_path)
        try:
            cur = conn.cursor()
            cur.execute(trim)
            if cur.description is None:
                return "(no rows)"
            columns = [d[0] for d in cur.description]
            rows = cur.fetchmany(limit)
        finally:
            conn.close()
    except Exception as exc:
        return "sqlite_query: " + str(exc)

    if not rows:
        return "(no rows)"
    if as_json:
        import json
        data = [dict(zip(columns, [cell(v) if isinstance(v, bytes) else v for v in row])) for row in rows]
        return json.dumps(data, ensure_ascii=False, indent=2).replace("\n", "\r\n")
    return format_rows(columns, rows, max_rows=limit)


if __name__ == "__main__":
    app.serve()
