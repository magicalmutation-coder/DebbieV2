import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


def _summarize(findings: List[Dict[str, Any]]) -> Dict[str, Dict[str, Any]]:
    """Reduce findings to {port: {service, product, version, state}}."""
    out = {}
    for f in findings or []:
        if "parse_error" in f:
            continue
        port = f.get("port")
        if not port:
            continue
        out[str(port)] = {
            "port": port,
            "service": f.get("service") or "",
            "product": f.get("product") or "",
            "version": f.get("version") or "",
            "state": f.get("state") or "",
        }
    return out


def diff_findings(old: List[Dict[str, Any]], new: List[Dict[str, Any]]) -> Dict[str, Any]:
    a, b = _summarize(old), _summarize(new)

    def _port(k):
        try:
            return int(k)
        except (TypeError, ValueError):
            return k

    added = [b[p] for p in b if p not in a]
    removed = [a[p] for p in a if p not in b]
    changed = []
    for p in a:
        if p in b and (a[p]["product"], a[p]["version"], a[p]["service"]) != \
                      (b[p]["product"], b[p]["version"], b[p]["service"]):
            changed.append({"port": _port(p), "before": a[p], "after": b[p]})
    return {
        "added": sorted(added, key=lambda x: x["port"]),
        "removed": sorted(removed, key=lambda x: x["port"]),
        "changed": sorted(changed, key=lambda x: _port(x["port"])),
        "unchanged_count": len([p for p in a if p in b]) - len(changed),
        "has_changes": bool(added or removed or changed),
    }


def find_previous_scan(data_dir, target: str, exclude_scan_id: str) -> Optional[Dict[str, Any]]:
    """Find the most recent completed scan of the same target."""
    from app.storage import PersistenceReader
    reader = PersistenceReader(data_dir)
    best = None
    for scan_id in reader.list_reports():
        if scan_id == exclude_scan_id:
            continue
        rep = reader.read(scan_id)
        if not rep:
            continue
        if rep.get("target") != target:
            continue
        if rep.get("status") not in ("completed", "timeout"):
            continue
        started = rep.get("started_at", 0)
        if best is None or started > best.get("started_at", 0):
            best = rep
    return best
