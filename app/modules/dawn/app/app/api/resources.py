import time
from pathlib import Path

from flask import Blueprint, current_app, jsonify, request

resources_bp = Blueprint("resources", __name__)

_CACHE = {"built_at": 0.0, "payload": None}
_CACHE_TTL = 600.0


def _dir_stats(path: Path):
    files = 0
    total = 0
    try:
        for item in path.rglob("*"):
            if item.is_file() and not item.name.startswith("."):
                files += 1
                try:
                    total += item.stat().st_size
                except OSError:
                    pass
    except OSError:
        pass
    return files, total


def _walk(root: Path, levels: int):
    entries = []
    try:
        children = sorted(root.iterdir())
    except OSError:
        return entries
    for child in children:
        if not child.is_dir() or child.name.startswith("."):
            continue
        files, total = _dir_stats(child)
        entry = {"name": child.name, "path": str(child), "files": files, "bytes": total}
        if levels > 1:
            sub_entries = []
            try:
                subs = sorted(child.iterdir())
            except OSError:
                subs = []
            for sub in subs:
                if sub.is_dir() and not sub.name.startswith("."):
                    sub_files, sub_total = _dir_stats(sub)
                    sub_entries.append({
                        "name": sub.name, "path": str(sub),
                        "files": sub_files, "bytes": sub_total,
                    })
            entry["children"] = sub_entries
        entries.append(entry)
    return entries


def _build():
    third_party = Path(
        current_app.config.get("THIRD_PARTY_DIR", "/app/v1/DebbieBotv1/third_party")
    )
    specs = [
        ("seclists", "SecLists", 2,
         "https://github.com/danielmiessler/SecLists"),
        ("payloadsallthethings", "PayloadsAllTheThings", 1,
         "https://github.com/swisskyrepo/PayloadsAllTheThings"),
    ]
    resources = []
    for resource_id, name, levels, source in specs:
        root = third_party / resource_id
        exists = root.is_dir()
        resources.append({
            "id": resource_id,
            "name": name,
            "source": source,
            "path": str(root),
            "exists": exists,
            "categories": _walk(root, levels) if exists else [],
        })
    system_dirb = Path("/usr/share/dirb/wordlists")
    if system_dirb.is_dir():
        files, total = _dir_stats(system_dirb)
        resources.append({
            "id": "dirb",
            "name": "dirb wordlists (system)",
            "source": "installed package",
            "path": str(system_dirb),
            "exists": True,
            "categories": [{
                "name": p.name, "path": str(p),
                "files": 1, "bytes": p.stat().st_size if p.is_file() else 0,
            } for p in sorted(system_dirb.iterdir())
                if p.is_file() and not p.name.startswith(".")],
        })
        del files, total
    return {"third_party_dir": str(third_party), "resources": resources}


@resources_bp.route("/resources", methods=["GET"])
def list_resources():
    """Inventory of imported wordlist/payload corpora with usable paths."""
    if request.args.get("refresh"):
        _CACHE["payload"] = None
    if _CACHE["payload"] is None or (time.time() - _CACHE["built_at"]) > _CACHE_TTL:
        _CACHE["payload"] = _build()
        _CACHE["built_at"] = time.time()
    return jsonify(_CACHE["payload"]), 200
