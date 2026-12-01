#!/usr/bin/env python3
"""code-tools.py - search / map / apply helpers for an AI coding agent's tool layer.

Subcommands
-----------
search    text or regex search (ripgrep, then grep, then a pure-Python walker)
map       lightweight per-language symbol map built with regexes
apply     apply a unified diff to the current tree, all-or-nothing
selftest  end-to-end smoke test of search, map and apply

Contract
--------
* search / map / apply print exactly one JSON object on stdout and nothing else.
* Diagnostics, tracebacks and progress notes go to stderr.
* Failures print ``{"ok": false, "error": "..."}`` and exit with status 1.
* Standard library only; every subprocess call is bounded by a timeout.
"""

from __future__ import annotations

import argparse
import contextlib
import fnmatch
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import traceback
from dataclasses import dataclass, field

SKIP_DIRS = frozenset({".git", "node_modules", "__pycache__", ".venv"})
SEARCH_MAX_FILE_BYTES = 2 * 1024 * 1024
MAP_MAX_FILE_BYTES = 512 * 1024
SUBPROCESS_TIMEOUT = 10
MAX_SYMBOLS = 500
MAX_TEXT_CHARS = 2000
MAX_PATCH_BYTES = 8 * 1024 * 1024
MAX_TIMEOUT = 600
MAX_DRIFT = 50
BOM = b"\xef\xbb\xbf"

USAGE_EPILOG = """examples:
  code-tools.py search --pattern TODO --path src --glob '*.py' --max 50
  code-tools.py map --path . --max-files 200
  code-tools.py apply --patch change.diff --dry-run
"""


class ToolError(Exception):
    """Recoverable failure reported to the caller as JSON."""

    def __init__(self, message: str, files=None):
        super().__init__(message)
        self.files = files


def _emit(obj) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=True) + "\n")
    sys.stdout.flush()


def _posix(path: str) -> str:
    return path.replace("\\", "/")


def _rel(path: str, base: str) -> str:
    try:
        rel = os.path.relpath(path, base)
    except ValueError:
        rel = path
    return _posix(rel)


def _decode(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


def _decode_text(data: bytes) -> str:
    if data.startswith(BOM):
        data = data[len(BOM):]
    return _decode(data)


def _encode(text: str) -> bytes:
    return text.encode("utf-8", "surrogateescape")


def _read_bytes(path: str, limit: int):
    try:
        size = os.path.getsize(path)
    except OSError:
        return None
    if size > limit:
        return None
    try:
        with open(path, "rb") as fh:
            return fh.read(limit + 1)
    except OSError:
        return None


def _looks_binary(data: bytes) -> bool:
    return b"\x00" in data[:8192]


def _walk_files(root: str, max_bytes: int):
    root = os.path.abspath(root)
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            try:
                if os.path.getsize(full) > max_bytes:
                    continue
            except OSError:
                continue
            yield _rel(full, root), full


def _run_capture(cmd, cwd=None):
    try:
        proc = subprocess.run(
            cmd, cwd=cwd, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=SUBPROCESS_TIMEOUT,
        )
    except FileNotFoundError as exc:
        raise ToolError(f"command not found: {cmd[0]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise ToolError(f"command timed out after {SUBPROCESS_TIMEOUT}s: {cmd[0]}") from exc
    return proc.returncode, proc.stdout, proc.stderr


def fnmatch_path(path: str, pattern: str) -> bool:
    return (fnmatch.fnmatchcase(path, pattern)
            or fnmatch.fnmatchcase(os.path.basename(path), pattern))


def _search_ripgrep(pattern, root, glob, fixed, max_matches, cwd):
    cmd = ["rg", "--json", "--no-config", "--hidden",
           "--max-filesize", str(SEARCH_MAX_FILE_BYTES)]
    for name in sorted(SKIP_DIRS):
        cmd += ["--glob", f"!{name}/**"]
    if glob:
        cmd += ["--glob", glob]
    if fixed:
        cmd.append("--fixed-strings")
    cmd += ["-e", pattern, "--", _rel(root, cwd) or "."]

    rc, out, err = _run_capture(cmd, cwd=cwd)
    if rc not in (0, 1):
        raise ToolError("rg failed: " + _decode(err).strip()[:800])

    matches = []
    truncated = False
    for raw in out.split(b"\n"):
        if not raw.strip():
            continue
        try:
            event = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            continue
        if event.get("type") != "match":
            continue
        data = event.get("data") or {}
        path = (data.get("path") or {}).get("text") or ""
        if not path:
            continue
        if len(matches) >= max_matches:
            truncated = True
            break
        text = ((data.get("lines") or {}).get("text") or "").split("\n")[0].rstrip("\r")
        matches.append({
            "file": _posix(os.path.normpath(path)),
            "line": int(data.get("line_number") or 0),
            "text": text[:MAX_TEXT_CHARS],
        })
    return matches, truncated


def _search_grep(pattern, root, glob, fixed, max_matches, cwd):
    cmd = ["grep", "-rn", "-Z", "-I"]
    for name in sorted(SKIP_DIRS):
        cmd += ["--exclude-dir", name]
    if glob:
        cmd += ["--include", glob]
    cmd += ["-F" if fixed else "-E", "-e", pattern, "--", root]

    rc, out, err = _run_capture(cmd, cwd=cwd)
    if rc not in (0, 1):
        raise ToolError("grep failed: " + _decode(err).strip()[:800])

    sizes = {}
    matches = []
    truncated = False
    for line in out.split(b"\n"):
        if b"\x00" not in line:
            continue
        raw_path, rest = line.split(b"\x00", 1)
        num, _, text = rest.partition(b":")
        try:
            lineno = int(num)
        except ValueError:
            continue
        file_path = _decode(raw_path)
        if file_path not in sizes:
            try:
                sizes[file_path] = os.path.getsize(file_path)
            except OSError:
                sizes[file_path] = -1
        if sizes[file_path] < 0 or sizes[file_path] > SEARCH_MAX_FILE_BYTES:
            continue
        if len(matches) >= max_matches:
            truncated = True
            break
        matches.append({
            "file": _rel(os.path.join(cwd, file_path), cwd),
            "line": lineno,
            "text": _decode(text).rstrip("\r")[:MAX_TEXT_CHARS],
        })
    return matches, truncated


def _search_python(pattern, root, glob, fixed, max_matches):
    try:
        rx = re.compile(re.escape(pattern) if fixed else pattern)
    except re.error as exc:
        raise ToolError(f"invalid regular expression: {exc}") from exc

    matches = []
    truncated = False
    for rel, full in _walk_files(root, SEARCH_MAX_FILE_BYTES):
        if glob and not fnmatch_path(rel, glob):
            continue
        data = _read_bytes(full, SEARCH_MAX_FILE_BYTES)
        if data is None or _looks_binary(data):
            continue
        for lineno, line in enumerate(_decode_text(data).split("\n"), 1):
            line = line.rstrip("\r")
            if not rx.search(line):
                continue
            if len(matches) >= max_matches:
                truncated = True
                break
            matches.append({"file": rel, "line": lineno, "text": line[:MAX_TEXT_CHARS]})
        if truncated:
            break
    return matches, truncated


def cmd_search(args):
    root = os.path.abspath(args.path or ".")
    if not os.path.isdir(root):
        raise ToolError(f"not a directory: {args.path}")
    if not args.pattern:
        raise ToolError("empty --pattern")
    cwd = os.getcwd()
    max_matches = max(1, int(args.max))
    glob = args.glob or None

    if shutil.which("rg"):
        matches, truncated = _search_ripgrep(args.pattern, root, glob, args.fixed, max_matches, cwd)
    elif shutil.which("grep"):
        matches, truncated = _search_grep(args.pattern, root, glob, args.fixed, max_matches, cwd)
    else:
        matches, truncated = _search_python(args.pattern, root, glob, args.fixed, max_matches)
    return {"ok": True, "matches": matches, "truncated": truncated}


def _p(pattern: str, kind=None):
    return (re.compile(pattern), kind)


_CONTROL_WORDS = frozenset(
    "if for while switch catch return new else do try using lock foreach throw "
    "sizeof typeof nameof await yield case default when".split()
)

_PATTERNS = {
    ".ps1": [_p(r"^\s*(?:function|filter)\s+(?P<name>[A-Za-z0-9_\-]+)", "function"),
             _p(r"^\s*class\s+(?P<name>[A-Za-z0-9_\-\.]+)", "class")],
    ".psm1": [_p(r"^\s*(?:function|filter)\s+(?P<name>[A-Za-z0-9_\-]+)", "function"),
              _p(r"^\s*class\s+(?P<name>[A-Za-z0-9_\-\.]+)", "class")],
    ".py": [_p(r"^\s*(?:async\s+)?def\s+(?P<name>[A-Za-z_]\w*)", "function"),
            _p(r"^\s*class\s+(?P<name>[A-Za-z_]\w*)", "class")],
    ".js": [_p(r"^\s*(?:export\s+(?:default\s+)?)?(?:async\s+)?function\s*\*?\s*(?P<name>[A-Za-z_$][\w$]*)", "function"),
            _p(r"^\s*(?:export\s+)?(?:default\s+)?class\s+(?P<name>[A-Za-z_$][\w$]*)", "class"),
            _p(r"^\s*(?:export\s+)?(?:const|let|var)\s+(?P<name>[A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?(?:\([^()]*\)|[A-Za-z_$][\w$]*)\s*=>", "function")],
    ".cs": [_p(r"^\s*(?:\[[^\]]*\]\s*)*(?:(?:public|private|protected|internal|static|abstract|sealed|partial|readonly|unsafe|new|file|ref)\s+)*(?P<kind>class|interface|struct|enum|record)\s+(?P<name>[A-Za-z_]\w*)"),
           _p(r"^\s*(?:(?:public|private|protected|internal|static|abstract|virtual|override|sealed|async|extern|unsafe|new|partial)\s+)+(?:[\w<>\[\],\.\?]+\s+)?(?P<name>[A-Za-z_]\w*)\s*\(", "method")],
    ".go": [_p(r"^\s*func\s+(?:\([^)]*\)\s*)?(?P<name>[A-Za-z_]\w*)", "function")],
    ".java": [_p(r"^\s*(?:(?:public|protected|private|static|final|abstract|sealed|strictfp)\s+)*(?P<kind>class|interface|enum|record)\s+(?P<name>[A-Za-z_$][\w$]*)"),
              _p(r"^\s*(?:(?:public|protected|private|static|final|abstract|synchronized|native|default|strictfp)\s+)+(?:<[^>]+>\s*)?(?:[\w<>\[\],\.\?\s]+?\s+)?(?P<name>[A-Za-z_$][\w$]*)\s*\(", "method")],
    ".rs": [_p(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:default\s+)?(?:async\s+)?(?:const\s+)?(?:unsafe\s+)?(?:extern\s+\"[^\"]*\"\s+)?fn\s+(?P<name>[A-Za-z_]\w*)", "function"),
            _p(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?P<kind>struct|enum|trait|union)\s+(?P<name>[A-Za-z_]\w*)")],
    ".rb": [_p(r"^\s*def\s+(?:self\.)?(?P<name>[A-Za-z_]\w*[!?=]?)", "function"),
            _p(r"^\s*(?P<kind>class|module)\s+(?P<name>[A-Za-z_][\w:]*)")],
    ".php": [_p(r"^\s*(?:(?:abstract|final|public|private|protected|static)\s+)*function\s+&?\s*(?P<name>[A-Za-z_]\w*)", "function"),
             _p(r"^\s*(?P<kind>class|interface|trait|enum)\s+(?P<name>[A-Za-z_]\w*)")],
    ".sql": [_p(r"(?i)^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:GLOBAL|LOCAL)\s+)?(?:(?:TEMP|TEMPORARY|UNLOGGED|MATERIALIZED|EXTERNAL)\s+)*(?P<kind>TABLE|VIEW|INDEX|FUNCTION|PROCEDURE|TRIGGER|SCHEMA|SEQUENCE|TYPE)\s+(?:IF\s+NOT\s+EXISTS\s+)?(?P<name>[A-Za-z0-9_\.\"`\[\]]+)")],
}

for _alias in (".ts", ".tsx", ".jsx", ".mjs", ".cjs"):
    _PATTERNS[_alias] = _PATTERNS[".js"]


def _scan_symbols(text: str, patterns) -> list:
    found = []
    for lineno, line in enumerate(text.split("\n"), 1):
        for rx, fixed_kind in patterns:
            match = rx.match(line)
            if not match:
                continue
            groups = match.groupdict()
            name = groups.get("name")
            if not name:
                break
            kind = (groups.get("kind") or fixed_kind or "symbol").lower()
            if name in _CONTROL_WORDS:
                break
            found.append({"name": name, "kind": kind, "line": lineno})
            break
    return found


def cmd_map(args):
    root = os.path.abspath(args.path or ".")
    if not os.path.isdir(root):
        raise ToolError(f"not a directory: {args.path}")
    max_files = max(1, int(args.max_files))

    files = []
    visited = 0
    total = 0
    truncated = False

    for rel, full in _walk_files(root, MAP_MAX_FILE_BYTES):
        patterns = _PATTERNS.get(os.path.splitext(full)[1].lower())
        if not patterns:
            continue
        if visited >= max_files:
            truncated = True
            break
        visited += 1
        data = _read_bytes(full, MAP_MAX_FILE_BYTES)
        if data is None or _looks_binary(data):
            continue
        symbols = _scan_symbols(_decode_text(data), patterns)
        if not symbols:
            continue
        room = MAX_SYMBOLS - total
        if len(symbols) > room:
            symbols = symbols[:room]
            truncated = True
        files.append({"file": rel, "symbols": symbols})
        total += len(symbols)
        if total >= MAX_SYMBOLS:
            truncated = True
            break
    return {"ok": True, "files": files, "truncated": truncated}


HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_TS_RE = re.compile(r"\s+\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}.*$")


@dataclass
class Hunk:
    index: int
    old_start: int
    old_count: int
    new_start: int
    new_count: int
    lines: list = field(default_factory=list)
    old_no_newline: bool = False
    new_no_newline: bool = False

    def header(self) -> str:
        return f"@@ -{self.old_start},{self.old_count} +{self.new_start},{self.new_count} @@"

    def first_context(self) -> str:
        for tag, text in self.lines:
            if tag in (" ", "-"):
                return text
        return ""


@dataclass
class FilePatch:
    old_path: str | None
    new_path: str | None
    hunks: list = field(default_factory=list)


def _header_path(raw: str):
    text = raw.split("\t")[0].strip()
    if "\t" not in raw:
        text = _TS_RE.sub("", text)
    if len(text) >= 2 and text.startswith('"') and text.endswith('"'):
        text = text[1:-1]
    if text == "/dev/null":
        return None
    return text


def parse_diff(text: str) -> list:
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    if text.endswith("\n"):
        text = text[:-1]
    raw_lines = text.split("\n")
    total = len(raw_lines)
    patches = []
    i = 0

    def is_header(idx: int) -> bool:
        return (raw_lines[idx].startswith("--- ")
                and idx + 1 < total
                and raw_lines[idx + 1].startswith("+++ "))

    while i < total:
        if not is_header(i):
            i += 1
            continue
        patch = FilePatch(old_path=_header_path(raw_lines[i][4:]),
                          new_path=_header_path(raw_lines[i + 1][4:]))
        i += 2
        while i < total and not is_header(i):
            line = raw_lines[i]
            match = HUNK_RE.match(line)
            if not match:
                i += 1
                continue
            hunk = Hunk(index=len(patch.hunks) + 1,
                        old_start=int(match.group(1)),
                        old_count=int(match.group(2) if match.group(2) is not None else 1),
                        new_start=int(match.group(3)),
                        new_count=int(match.group(4) if match.group(4) is not None else 1))
            i += 1
            old_seen = new_seen = 0
            last_tag = ""
            while i < total and (old_seen < hunk.old_count or new_seen < hunk.new_count):
                body = raw_lines[i]
                if body.startswith("\\"):
                    if last_tag == "+":
                        hunk.new_no_newline = True
                    elif last_tag in (" ", "-"):
                        hunk.old_no_newline = True
                    i += 1
                    continue
                if body == "":
                    tag, content = " ", ""
                else:
                    tag, content = body[0], body[1:]
                if tag == " ":
                    if old_seen >= hunk.old_count or new_seen >= hunk.new_count:
                        break
                    old_seen += 1
                    new_seen += 1
                elif tag == "-":
                    if old_seen >= hunk.old_count:
                        break
                    old_seen += 1
                elif tag == "+":
                    if new_seen >= hunk.new_count:
                        break
                    new_seen += 1
                else:
                    break
                hunk.lines.append((tag, content))
                last_tag = tag
                i += 1
            while i < total and raw_lines[i].startswith("\\"):
                if last_tag == "+":
                    hunk.new_no_newline = True
                elif last_tag in (" ", "-"):
                    hunk.old_no_newline = True
                i += 1
            if old_seen != hunk.old_count or new_seen != hunk.new_count:
                print(f"note: hunk #{hunk.index} declares -{hunk.old_count}/+{hunk.new_count} "
                      f"but carries -{old_seen}/+{new_seen}", file=sys.stderr)
            patch.hunks.append(hunk)
        patches.append(patch)
    return [p for p in patches if p.hunks or p.old_path or p.new_path]


def _safe_path(raw: str, root_real: str) -> str:
    text = raw.strip().replace("\\", "/")
    if text.startswith("a/") or text.startswith("b/"):
        text = text[2:]
    if re.match(r"^[A-Za-z]:", text) or text.startswith("/"):
        raise ToolError(f"absolute path not allowed in patch: {raw!r}")
    parts = [part for part in text.split("/") if part not in ("", ".")]
    if any(part == ".." for part in parts):
        raise ToolError(f"path traversal not allowed in patch: {raw!r}")
    rel = "/".join(parts)
    if not rel:
        raise ToolError(f"empty path in patch: {raw!r}")
    full = os.path.realpath(os.path.join(root_real, *parts))
    if full != root_real and not full.startswith(root_real + os.sep):
        raise ToolError(f"path escapes the tree: {raw!r}")
    return rel


def _match_at(old_lines, hunk, pos):
    idx = pos
    for tag, text in hunk.lines:
        if tag in (" ", "-"):
            if idx >= len(old_lines) or old_lines[idx] != text:
                return None
            idx += 1
    return idx


def _apply_hunks(old_lines, hunks, rel):
    result = []
    cursor = 0
    drift = 0
    for hunk in hunks:
        expected = (hunk.old_start - 1 + drift) if hunk.old_count > 0 else (hunk.old_start + drift)
        expected = max(0, min(expected, len(old_lines)))
        offsets = [0]
        for step in range(1, MAX_DRIFT + 1):
            offsets.append(-step)
            offsets.append(step)
        chosen = None
        for delta in offsets:
            pos = expected + delta
            if pos < cursor or pos > len(old_lines):
                continue
            end = _match_at(old_lines, hunk, pos)
            if end is not None:
                chosen = (pos, end)
                break
        if chosen is None:
            raise ToolError(
                f"{rel}: hunk #{hunk.index} {hunk.header()} did not apply; no matching "
                f"context within +/-{MAX_DRIFT} lines of line {expected + 1}. "
                f"Expected first context line: {hunk.first_context()!r}")
        pos, end = chosen
        drift = pos - (hunk.old_start - 1 if hunk.old_count > 0 else hunk.old_start)
        result.extend(old_lines[cursor:pos])
        walker = pos
        for tag, text in hunk.lines:
            if tag == " ":
                result.append(old_lines[walker])
                walker += 1
            elif tag == "-":
                walker += 1
            else:
                result.append(text)
        cursor = end
    result.extend(old_lines[cursor:])
    return result


def _read_lines(full: str):
    with open(full, "rb") as fh:
        data = fh.read(MAX_PATCH_BYTES + 1)
    if len(data) > MAX_PATCH_BYTES:
        raise ToolError(f"file too large to patch: {full}")
    bom = data.startswith(BOM)
    if bom:
        data = data[len(BOM):]
    crlf = b"\r\n" in data
    text = _decode(data)
    if crlf:
        text = text.replace("\r\n", "\n")
    elif "\r" in text:
        text = text.replace("\r", "\n")
    if text == "":
        return [], crlf, True, bom
    final_newline = text.endswith("\n")
    lines = text.split("\n")
    if final_newline:
        lines.pop()
    return lines, crlf, final_newline, bom


def _encode_lines(lines, crlf, final_newline, bom=False):
    text = "\n".join(lines)
    if final_newline and lines:
        text += "\n"
    if crlf:
        text = text.replace("\n", "\r\n")
    data = _encode(text)
    return BOM + data if bom and data else data


def _decode_patch(raw: bytes) -> str:
    if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
        return raw.decode("utf-16", "replace")
    if raw.startswith(BOM):
        raw = raw[len(BOM):]
    return _decode(raw)


def cmd_run(args):
    """Run a command in a directory, bounded, and return its output."""
    cwd = os.path.abspath(args.cwd or ".")
    if not os.path.isdir(cwd):
        raise ToolError(f"not a directory: {args.cwd}")
    timeout = max(1, min(MAX_TIMEOUT, int(args.timeout)))
    try:
        proc = subprocess.run(
            ["sh", "-lc", args.command], cwd=cwd, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
        )
        code = proc.returncode
        out = proc.stdout.decode("utf-8", "replace")
        err = proc.stderr.decode("utf-8", "replace")
        timed_out = False
    except subprocess.TimeoutExpired as exc:
        code = 124
        out = (exc.stdout or b"").decode("utf-8", "replace")
        err = (exc.stderr or b"").decode("utf-8", "replace") + "\ntimed out"
        timed_out = True
    return {"ok": True, "exit": code, "stdout": out[-200000:], "stderr": err[-100000:],
            "timed_out": timed_out}


def cmd_apply(args):
    cwd = os.path.abspath(args.cwd or ".")
    if not os.path.isdir(cwd):
        raise ToolError(f"not a directory: {args.cwd}")
    os.chdir(cwd)
    try:
        with open(args.patch, "rb") as fh:
            raw = fh.read(MAX_PATCH_BYTES + 1)
    except OSError as exc:
        raise ToolError(f"cannot read patch file {args.patch}: {exc}") from exc
    if len(raw) > MAX_PATCH_BYTES:
        raise ToolError(f"patch file too large (> {MAX_PATCH_BYTES} bytes)")
    text = _decode_patch(raw)
    if not text.strip():
        raise ToolError("patch file is empty")

    root = os.getcwd()
    root_real = os.path.realpath(root)
    file_patches = parse_diff(text)
    if not file_patches:
        raise ToolError("no file sections found in patch (expected '--- '/'+++ ' headers)")

    results = []
    pending = []
    for patch in file_patches:
        if patch.old_path is None and patch.new_path is None:
            raise ToolError("malformed patch: both sides are /dev/null", results)
        created = patch.old_path is None
        deleted = patch.new_path is None
        raw_target = patch.new_path if patch.new_path is not None else patch.old_path
        try:
            rel = _safe_path(raw_target, root_real)
        except ToolError as exc:
            raise ToolError(str(exc), results) from exc
        full = os.path.join(root, rel)

        if created:
            if os.path.exists(full):
                raise ToolError(f"{rel}: patch creates a new file but it already exists", results)
            old_lines, crlf, final_newline, bom = [], False, True, False
        else:
            if not os.path.isfile(full):
                raise ToolError(f"{rel}: no such file to patch", results)
            try:
                old_lines, crlf, final_newline, bom = _read_lines(full)
            except (OSError, ToolError) as exc:
                raise ToolError(str(exc), results) from exc

        try:
            new_lines = _apply_hunks(old_lines, patch.hunks, rel)
        except ToolError as exc:
            raise ToolError(str(exc), results) from exc

        added = sum(1 for h in patch.hunks for tag, _ in h.lines if tag == "+")
        removed = sum(1 for h in patch.hunks for tag, _ in h.lines if tag == "-")
        if deleted and new_lines:
            raise ToolError(f"{rel}: deletion hunk left {len(new_lines)} line(s) behind", results)
        if any(h.new_no_newline for h in patch.hunks):
            final_newline = False

        results.append({"path": rel, "added": added, "removed": removed, "created": created})
        pending.append({"rel": rel, "full": full, "delete": deleted,
                        "data": None if deleted else _encode_lines(new_lines, crlf, final_newline, bom)})

    if not args.dry_run:
        for item in pending:
            try:
                if item["delete"]:
                    os.unlink(item["full"])
                    continue
                parent = os.path.dirname(item["full"]) or "."
                if not os.path.isdir(parent):
                    os.makedirs(parent, exist_ok=True)
                fd, tmp = tempfile.mkstemp(dir=parent, prefix=".code-tools-", suffix=".tmp")
                try:
                    with os.fdopen(fd, "wb") as fh:
                        fh.write(item["data"])
                    with contextlib.suppress(OSError):
                        os.chmod(tmp, os.stat(item["full"]).st_mode & 0o7777)
                    os.replace(tmp, item["full"])
                except BaseException:
                    with contextlib.suppress(OSError):
                        os.unlink(tmp)
                    raise
            except OSError as exc:
                raise ToolError(f"failed to write {item['rel']}: {exc}", results) from exc

    return {"ok": True, "dry_run": bool(args.dry_run), "files": results}


SELFTEST_ALPHA = "def one():\n    return 1\n\ndef two():\n    return 2\n"
SELFTEST_ALPHA_NEW = "def one():\n    return 10\n    # patched\n\ndef two():\n    return 2\n"
SELFTEST_BETA = "hello\nworld\n"
SELFTEST_BETA_NEW = "hello\nthere\n"
SELFTEST_GAMMA = "new file\nsecond line\n"

SELFTEST_PATCH = """--- a/alpha.py
+++ b/alpha.py
@@ -1,5 +1,6 @@
 def one():
-    return 1
+    return 10
+    # patched
 
 def two():
     return 2
--- a/beta.txt
+++ b/beta.txt
@@ -1,2 +1,2 @@
 hello
-world
+there
--- /dev/null
+++ b/gamma.txt
@@ -0,0 +1,2 @@
+new file
+second line
"""


def _invoke(argv, cwd=None):
    buffer = io.StringIO()
    previous = os.getcwd()
    if cwd:
        os.chdir(cwd)
    try:
        with contextlib.redirect_stdout(buffer):
            code = _run(argv)
    finally:
        os.chdir(previous)
    return code, buffer.getvalue()


def cmd_selftest(_args=None) -> int:
    try:
        with tempfile.TemporaryDirectory(prefix="code-tools-selftest-") as tmpdir:
            tmpdir = os.path.abspath(tmpdir)
            alpha = os.path.join(tmpdir, "alpha.py")
            beta = os.path.join(tmpdir, "beta.txt")
            gamma = os.path.join(tmpdir, "gamma.txt")
            patch_file = os.path.join(tmpdir, "change.diff")

            with open(alpha, "w", encoding="utf-8", newline="") as fh:
                fh.write(SELFTEST_ALPHA)
            with open(beta, "w", encoding="utf-8", newline="") as fh:
                fh.write(SELFTEST_BETA)
            with open(patch_file, "w", encoding="utf-8", newline="") as fh:
                fh.write(SELFTEST_PATCH)

            code, out = _invoke(["apply", "--patch", patch_file, "--dry-run"], cwd=tmpdir)
            assert code == 0, f"dry-run exited {code}: {out}"
            dry = json.loads(out)
            assert dry["ok"] is True and dry["dry_run"] is True, f"dry-run output: {out}"
            assert dry["files"][0]["added"] == 2 and dry["files"][0]["removed"] == 1, dry["files"]
            assert open(alpha, encoding="utf-8").read() == SELFTEST_ALPHA

            code, out = _invoke(["apply", "--patch", patch_file], cwd=tmpdir)
            assert code == 0, f"apply exited {code}: {out}"
            applied = json.loads(out)
            assert applied["ok"] is True and applied["dry_run"] is False, out
            paths = [entry["path"] for entry in applied["files"]]
            assert paths == ["alpha.py", "beta.txt", "gamma.txt"], paths
            assert applied["files"][2]["created"] is True
            assert open(alpha, encoding="utf-8", newline="").read() == SELFTEST_ALPHA_NEW
            assert open(beta, encoding="utf-8", newline="").read() == SELFTEST_BETA_NEW
            assert open(gamma, encoding="utf-8", newline="").read() == SELFTEST_GAMMA

            code, out = _invoke(["search", "--pattern", "there", "--path", "."], cwd=tmpdir)
            assert code == 0, f"search exited {code}: {out}"
            found = json.loads(out)
            assert found["ok"] is True and found["matches"], out
            assert any(m["file"] == "beta.txt" and m["line"] == 2 for m in found["matches"])

            code, out = _invoke(["search", "--pattern", "def one():", "--fixed", "--path", "."], cwd=tmpdir)
            assert code == 0 and json.loads(out)["ok"] is True, out

            code, out = _invoke(["map", "--path", "."], cwd=tmpdir)
            assert code == 0, f"map exited {code}: {out}"
            symbols = json.loads(out)
            assert symbols["ok"] is True, out
            alpha_entry = next((f for f in symbols["files"] if f["file"] == "alpha.py"), None)
            assert alpha_entry is not None, symbols["files"]
            names = {s["name"] for s in alpha_entry["symbols"]}
            assert names == {"one", "two"}, names
            assert all(s["kind"] == "function" for s in alpha_entry["symbols"])

        print("selftest ok")
        return 0
    except AssertionError as exc:
        print(f"selftest FAILED: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001
        print(f"selftest FAILED: {type(exc).__name__}: {exc}", file=sys.stderr)
        traceback.print_exc(file=sys.stderr)
        return 1


class _ArgumentParser(argparse.ArgumentParser):
    def error(self, message):
        _emit({"ok": False, "error": f"argument error: {message}"})
        raise SystemExit(1)


def build_parser() -> argparse.ArgumentParser:
    parser = _ArgumentParser(prog="code-tools.py",
                             description="search, map and patch tools for an AI coding agent.",
                             epilog=USAGE_EPILOG,
                             formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    search = sub.add_parser("search")
    search.add_argument("--pattern", required=True)
    search.add_argument("--path", default=".")
    search.add_argument("--glob", default=None)
    search.add_argument("--max", type=int, default=200)
    search.add_argument("--fixed", action="store_true")

    symbol_map = sub.add_parser("map")
    symbol_map.add_argument("--path", default=".")
    symbol_map.add_argument("--max-files", type=int, default=400, dest="max_files")

    apply_cmd = sub.add_parser("apply")
    apply_cmd.add_argument("--patch", required=True)
    apply_cmd.add_argument("--dry-run", action="store_true", dest="dry_run")
    apply_cmd.add_argument("--cwd", default=".")

    run_cmd = sub.add_parser("run")
    # dest="command": the subparser's own dest is `cmd`, so a `--cmd` option
    # would overwrite the dispatch field and every run would be "unknown".
    run_cmd.add_argument("--cmd", required=True, dest="command")
    run_cmd.add_argument("--cwd", default=".")
    run_cmd.add_argument("--timeout", type=int, default=120)

    sub.add_parser("selftest")
    return parser


def _run(argv) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.cmd == "selftest":
        return cmd_selftest(args)
    try:
        if args.cmd == "search":
            payload = cmd_search(args)
        elif args.cmd == "map":
            payload = cmd_map(args)
        elif args.cmd == "apply":
            payload = cmd_apply(args)
        elif args.cmd == "run":
            payload = cmd_run(args)
        else:
            raise ToolError(f"unknown command: {args.cmd}")
    except ToolError as exc:
        failure = {"ok": False, "error": str(exc)}
        if exc.files is not None:
            failure["files"] = exc.files
        _emit(failure)
        print(str(exc), file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001
        traceback.print_exc(file=sys.stderr)
        _emit({"ok": False, "error": f"{type(exc).__name__}: {exc}"})
        return 1
    _emit(payload)
    return 0


def main(argv=None) -> int:
    return _run(list(sys.argv[1:] if argv is None else argv))


if __name__ == "__main__":
    sys.exit(main())
