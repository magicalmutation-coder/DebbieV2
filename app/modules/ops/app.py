"""Ops - is the machine all right?

The Python port of modules\\ops. It reads and changes nothing: disk per drive, the size
of jobs / logs / trash / media, the settings file's age, and the newest backup. The rest
of the Ops page (runs, routines, bridges, python apps) comes from routes that already
exist, which is why this app is small.

The only platform-specific part is the drive list. On Windows it uses GetLogicalDrives and
GetDriveType through ctypes so a disconnected network mapping (M:, P:) is skipped rather
than hanging a walk; elsewhere it reports the root. Everything else is os.scandir, which
is stdlib everywhere.
"""

import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("ops", version="2.0", label="Ops",
          description="One screen for 'is the machine all right?': disk, folder sizes, settings age and the newest backup - read-only.")

GB = 1024.0 ** 3
MB = 1024.0 ** 2
KB = 1024.0
DRIVE_REMOTE = 4
DRIVE_NO_ROOT = 1


def host_root():
    return (app.root or "").strip() or app.data


def dir_size(path):
    total = 0.0
    if not os.path.isdir(path):
        return 0.0
    for entry in os.scandir(path):
        try:
            if entry.is_dir(follow_symlinks=False):
                total += dir_size(entry.path)
            elif entry.is_file(follow_symlinks=False):
                total += float(entry.stat().st_size)
        except OSError:
            continue
    return total


def drive_list():
    """(name, used, free, total) per drive, skipping what cannot be read."""
    out = []
    if os.name == "nt":
        import ctypes
        try:
            mask = ctypes.windll.kernel32.GetLogicalDrives()
        except Exception:
            mask = 0
        for i in range(26):
            if not (mask >> i) & 1:
                continue
            root = chr(ord("A") + i) + ":\\"
            try:
                kind = ctypes.windll.kernel32.GetDriveTypeW(ctypes.c_wchar_p(root))
            except Exception:
                kind = 0
            if kind in (DRIVE_REMOTE, DRIVE_NO_ROOT):
                continue
            try:
                usage = __import__("shutil").disk_usage(root)
            except Exception:
                continue
            total = float(usage.total)
            if total <= 0:
                continue
            out.append({"name": root[0], "used": float(usage.used),
                        "free": float(usage.free), "total": total})
    else:
        try:
            usage = __import__("shutil").disk_usage("/")
            out.append({"name": "/", "used": float(usage.used),
                        "free": float(usage.free), "total": float(usage.total)})
        except Exception:
            pass
    return out


def files_size(path, pattern=None):
    total = 0.0
    if not os.path.isdir(path):
        return 0.0
    for entry in os.scandir(path):
        try:
            if not entry.is_file(follow_symlinks=False):
                continue
            name = entry.name.lower()
            if pattern == "log" and not name.endswith(".log"):
                continue
            if pattern == "logstar" and ".log" not in name:
                continue
            total += float(entry.stat().st_size)
        except OSError:
            continue
    return total


def stamp(seconds):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(seconds)) if seconds else "never"


def human(n):
    n = float(n or 0)
    if n >= GB:
        return "%.1f GB" % (n / GB)
    if n >= MB:
        return "%.1f MB" % (n / MB)
    if n >= KB:
        return "%.0f KB" % (n / KB)
    return "%.0f B" % n


def state():
    root = host_root()
    jobs = os.path.join(root, "jobs")
    logs = files_size(jobs, "log") + files_size(os.path.join(jobs, "apps"), "logstar")

    notes = 0
    notes_dir = os.path.join(root, "notes")
    if os.path.isdir(notes_dir):
        notes = sum(1 for e in os.scandir(notes_dir)
                    if e.is_file() and e.name.lower().endswith(".md"))

    settings_path = os.path.join(root, "ollamamon.settings.json")
    settings_at = 0.0
    settings_bytes = 0.0
    if os.path.exists(settings_path):
        st = os.stat(settings_path)
        settings_at = float(int(st.st_mtime))
        settings_bytes = float(st.st_size)

    backup_dir = os.path.join(root, "backups")
    newest_at = 0.0
    newest_name = ""
    count = 0
    if os.path.isdir(backup_dir):
        best = 0.0
        for entry in os.scandir(backup_dir):
            if not entry.is_file(follow_symlinks=False):
                continue
            count += 1
            m = float(entry.stat().st_mtime)
            if m > best:
                best, newest_at, newest_name = m, m, entry.name

    # The dashboard's own uptime is in jobs\server.json; this process has only just
    # started, so reporting its uptime would always say "a minute".
    uptime = float(time.time() - getattr(app, "started", time.time()))
    try:
        import json
        with open(os.path.join(jobs, "server.json"), "r", encoding="utf-8") as fh:
            started = json.load(fh).get("started") or ""
        if started:
            from datetime import datetime
            uptime = float(time.time() - datetime.fromisoformat(started).timestamp())
    except Exception:
        pass

    return {
        "ok": True,
        "app": root,
        "uptime": uptime,
        "drives": drive_list(),
        "sizes": {
            "jobs": dir_size(jobs),
            "logs": logs,
            "trash": dir_size(os.path.join(root, "workspace", ".trash")),
            "media": dir_size(os.path.join(root, "workspace", "media")),
            "notes": notes,
        },
        "settings": {"at": settings_at, "bytes": settings_bytes},
        "backups": {"dir": backup_dir, "count": count, "newest": newest_at, "newestName": newest_name},
    }


@app.route("GET", "/state")
def r_state(req):
    return state()


@app.tool("ops_status", policy="allow",
          description="Disk free/used per drive, the size of jobs/logs/trash/media, the settings file age and the newest backup. Use it before blaming storage.",
          parameters={"type": "object", "properties": {}, "required": []})
def t_status(args):
    s = state()
    lines = []
    for d in s["drives"]:
        pct = round(d["free"] / d["total"] * 100) if d["total"] > 0 else 0
        lines.append("drive %s: %s free of %s (%d%%)" % (d["name"], human(d["free"]), human(d["total"]), pct))
    sz = s["sizes"]
    lines.append("jobs %s, logs %s, trash %s, media %s, notes %d" % (
        human(sz["jobs"]), human(sz["logs"]), human(sz["trash"]), human(sz["media"]), int(sz["notes"])))
    lines.append("settings written " + stamp(s["settings"]["at"]))
    b = s["backups"]
    lines.append("backups: %d%s" % (b["count"], (", newest " + b["newestName"]) if b["count"] else (" (none under " + b["dir"] + ")")))
    return "\n".join(lines)


if __name__ == "__main__":
    app.serve()
