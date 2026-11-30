import json
import math
import os
import time
import hashlib
import random
import threading
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)


# Normalize nmap service names to canonical fingerprint service names
SERVICE_ALIASES = {
    "netbios-ssn": "smb",
    "microsoft-ds": "smb",
    "https": "http",
    "ssl/http": "http",
    "http-proxy": "http",
    "postgres": "postgresql",
    "ms-wbt-server": "rdp",
    "submission": "smtp",
    "microsoft-httpapi": "http",
    "webcache": "http",
}


class PlaybookStore:
    """Persistent store of learned exploitation playbooks.

    A playbook captures a module + payload that worked (or was tried) against a
    specific service fingerprint. Playbooks are ranked with a Laplace-smoothed
    success rate and a recency decay, so successful and recent techniques are
    tried first without needing an LLM.
    """

    def __init__(self, data_dir, filename: str = "playbooks.json"):
        self.path = Path(data_dir) / filename
        self._lock = threading.Lock()
        self._cache = None

    # ---------- fingerprinting ----------

    @staticmethod
    def _version_bucket(version: str) -> str:
        """Reduce a version string to a major.minor bucket."""
        if not version:
            return "unknown"
        import re
        m = re.search(r"(\d+)\.(\d+)", version)
        if m:
            return f"{m.group(1)}.{m.group(2)}"
        m = re.search(r"(\d+)", version)
        if m:
            return m.group(1)
        return "unknown"

    @classmethod
    def fingerprint(cls, finding: Dict[str, Any]) -> Dict[str, str]:
        """Build a canonical service fingerprint from a scan finding."""
        service = (finding.get("service") or "unknown").lower().strip()
        service = SERVICE_ALIASES.get(service, service)
        product = (finding.get("product") or "").lower().strip()
        product_key = product.split()[0] if product else ""
        version = finding.get("version") or ""
        return {
            "service": service,
            "product": product_key,
            "version_bucket": cls._version_bucket(version),
        }

    @staticmethod
    def fingerprint_key(fp: Dict[str, str]) -> str:
        return f"{fp['service']}|{fp['product']}|{fp['version_bucket']}"

    # ---------- persistence ----------

    def _load(self) -> Dict[str, Any]:
        if self._cache is not None:
            return self._cache
        if self.path.exists():
            try:
                self._cache = json.loads(self.path.read_text())
            except Exception as e:
                logger.warning(f"Failed to load playbooks: {e}")
                self._cache = {"playbooks": {}}
        else:
            self._cache = {"playbooks": {}}
        return self._cache

    def _save(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self._cache, indent=2))
            os.replace(tmp, self.path)
        except Exception as e:
            logger.error(f"Failed to save playbooks: {e}")

    # ---------- scoring ----------

    @staticmethod
    def _score(pb: Dict[str, Any]) -> float:
        """Laplace-smoothed success rate with a recency decay."""
        stats = pb.get("stats", {})
        runs = stats.get("runs", 0)
        successes = stats.get("successes", 0)
        sr = (successes + 1) / (runs + 2)  # Laplace smoothing

        last_success = stats.get("last_success_ts", 0)
        if last_success:
            days = max(0.0, (time.time() - last_success) / 86400.0)
            recency = math.exp(-0.05 * days)
        else:
            recency = 0.5  # never succeeded; mild penalty

        return sr * recency

    @staticmethod
    def _confidence(pb: Dict[str, Any]) -> float:
        """How much we trust this playbook (grows with runs)."""
        runs = pb.get("stats", {}).get("runs", 0)
        return min(1.0, runs / 5.0)

    # ---------- query ----------

    def get_candidates(self, finding: Dict[str, Any], min_score: float = 0.15,
                       top_n: int = 5) -> List[Dict[str, Any]]:
        """Return ranked playbooks matching a finding's fingerprint."""
        with self._lock:
            data = self._load()
            fps = self.fingerprint(finding)
            key = self.fingerprint_key(fps)

            matches = []
            for pb in data["playbooks"].values():
                pb_fp = dict(pb.get("fingerprint", {}))
                pb_fp["service"] = SERVICE_ALIASES.get(pb_fp.get("service", ""), pb_fp.get("service", ""))
                pb_key = self.fingerprint_key(pb_fp)
                pb_product = pb_fp.get("product", "")
                finding_product = fps["product"]
                # Products are compared, not just services: a playbook learned for
                # one product must not be replayed against a different one.
                if pb_product and finding_product and pb_product != finding_product:
                    continue
                if pb_key == key:
                    sim = 1.0
                elif pb_fp.get("service") == fps["service"] and pb_product == finding_product:
                    sim = 0.7
                elif pb_fp.get("service") == fps["service"]:
                    sim = 0.4
                else:
                    continue

                score = self._score(pb) * sim
                if score >= min_score:
                    entry = dict(pb)
                    entry["score"] = round(score, 4)
                    entry["fingerprint_similarity"] = sim
                    matches.append(entry)

            matches.sort(key=lambda x: x["score"], reverse=True)
            return matches[:top_n]

    def thompson_select(self, candidates: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
        """Pick a candidate via Thompson sampling on its Beta posterior."""
        if not candidates:
            return None
        scored = []
        for c in candidates:
            stats = c.get("stats", {})
            a = stats.get("successes", 0) + 1
            b = max(0, stats.get("runs", 0) - stats.get("successes", 0)) + 1
            scored.append((random.betavariate(a, b), c))
        scored.sort(key=lambda x: x[0], reverse=True)
        return scored[0][1]

    # ---------- mutation ----------

    @staticmethod
    def _make_id(fps: Dict[str, str], module: str) -> str:
        raw = f"{PlaybookStore.fingerprint_key(fps)}|{module}"
        return "pb_" + hashlib.sha1(raw.encode()).hexdigest()[:12]

    def promote(self, finding: Dict[str, Any], module: str,
                payload_preference: str = "auto",
                options: Optional[Dict[str, str]] = None,
                origin: str = "llm",
                reference: str = "",
                seed: bool = False) -> Dict[str, Any]:
        """Create (or fetch) a playbook for a fingerprint + module.

        seed=True gives the playbook a prior success (documented technique),
        so it surfaces during matching without having been run here yet.
        """
        with self._lock:
            data = self._load()
            fps = self.fingerprint(finding)
            pb_id = self._make_id(fps, module)
            if pb_id not in data["playbooks"]:
                now = time.time()
                stats = {
                    "runs": 1 if seed else 0,
                    "successes": 1 if seed else 0,
                    "last_run_ts": 0,
                    "last_success_ts": now if seed else 0,
                }
                data["playbooks"][pb_id] = {
                    "id": pb_id,
                    "fingerprint": fps,
                    "module": module,
                    "payload_preference": payload_preference,
                    "options": options or {},
                    "origin": origin,
                    "reference": reference[:500],
                    "created_ts": now,
                    "stats": stats,
                }
                self._save()
                logger.info(f"Promoted new playbook {pb_id} ({module}) for {self.fingerprint_key(fps)}")
            return data["playbooks"][pb_id]

    def record_outcome(self, finding: Dict[str, Any], module: str, success: bool,
                       payload_preference: str = "auto",
                       options: Optional[Dict[str, str]] = None) -> None:
        """Record an exploitation attempt outcome and update stats."""
        with self._lock:
            data = self._load()
            fps = self.fingerprint(finding)
            pb_id = self._make_id(fps, module)
            pb = data["playbooks"].get(pb_id)
            if pb is None:
                pb = {
                    "id": pb_id,
                    "fingerprint": fps,
                    "module": module,
                    "payload_preference": payload_preference,
                    "options": options or {},
                    "origin": "observed",
                    "created_ts": time.time(),
                    "stats": {"runs": 0, "successes": 0, "last_run_ts": 0, "last_success_ts": 0},
                }
                data["playbooks"][pb_id] = pb

            pb["stats"]["runs"] = pb["stats"].get("runs", 0) + 1
            pb["stats"]["last_run_ts"] = time.time()
            if success:
                pb["stats"]["successes"] = pb["stats"].get("successes", 0) + 1
                pb["stats"]["last_success_ts"] = time.time()
            self._save()

    # ---------- admin ----------

    def list_all(self) -> List[Dict[str, Any]]:
        with self._lock:
            data = self._load()
            items = []
            for pb in data["playbooks"].values():
                entry = dict(pb)
                entry["score"] = round(self._score(pb), 4)
                entry["confidence"] = round(self._confidence(pb), 3)
                items.append(entry)
            items.sort(key=lambda x: x["score"], reverse=True)
            return items

    def stats(self) -> Dict[str, Any]:
        with self._lock:
            data = self._load()
            pbs = list(data["playbooks"].values())
            total_runs = sum(p.get("stats", {}).get("runs", 0) for p in pbs)
            total_success = sum(p.get("stats", {}).get("successes", 0) for p in pbs)
            by_service: Dict[str, int] = {}
            seeds = 0
            for p in pbs:
                svc = p.get("fingerprint", {}).get("service", "unknown")
                by_service[svc] = by_service.get(svc, 0) + 1
                if str(p.get("origin", "")).startswith(("exploitdb", "walkthrough")):
                    seeds += 1
            return {
                "playbooks": len(pbs),
                "seeds": seeds,
                "learned": len(pbs) - seeds,
                "total_runs": total_runs,
                "total_successes": total_success,
                "overall_success_rate": round(total_success / total_runs, 3) if total_runs else 0.0,
                "by_service": by_service,
            }

    def delete(self, playbook_id: str) -> bool:
        with self._lock:
            data = self._load()
            if playbook_id in data["playbooks"]:
                del data["playbooks"][playbook_id]
                self._save()
                return True
            return False
