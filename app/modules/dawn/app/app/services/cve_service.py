import json
import time
import logging
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)

NVD_URL = "https://services.nvd.nist.gov/rest/json/cves/2.0"
KEV_URL = "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json"


class CveService:
    """Live CVE intelligence from NVD + CISA KEV, with an on-disk cache.

    Cache keeps the tool useful offline and avoids hammering public APIs.
    """

    def __init__(self, data_dir, api_key: str = "", cache_hours: int = 24):
        self.data_dir = Path(data_dir)
        self.cache_path = self.data_dir / "cve_cache.json"
        self.kev_path = self.data_dir / "kev_cache.json"
        self.api_key = (api_key or "").strip()
        self.cache_seconds = max(1, int(cache_hours)) * 3600
        self._cache = self._load_json(self.cache_path, {})
        self._kev = self._load_json(self.kev_path, {})

    # ---------- cache ----------

    @staticmethod
    def _load_json(path: Path, default):
        if path.exists():
            try:
                return json.loads(path.read_text(encoding="utf-8"))
            except Exception:
                return default
        return default

    def _save_json(self, path: Path, data):
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(data, indent=2), encoding="utf-8")
        except Exception as e:
            logger.error(f"CVE cache write failed: {e}")

    def _cached(self, key: str) -> Optional[Any]:
        entry = self._cache.get(key)
        if entry and (time.time() - entry.get("ts", 0)) < self.cache_seconds:
            return entry.get("data")
        return None

    def _store(self, key: str, data) -> None:
        self._cache[key] = {"ts": time.time(), "data": data}
        self._save_json(self.cache_path, self._cache)

    # ---------- http ----------

    def _get_json(self, url: str, timeout: int = 25) -> Optional[Any]:
        try:
            headers = {"User-Agent": "penpal-cve/1.0"}
            if self.api_key and "nvd.nist.gov" in url:
                headers["apiKey"] = self.api_key
            req = urllib.request.Request(url, headers=headers)
            return json.loads(urllib.request.urlopen(req, timeout=timeout).read())
        except Exception as e:
            logger.warning(f"CVE HTTP fetch failed ({url}): {e}")
            return None

    # ---------- NVD ----------

    @staticmethod
    def _parse_nvd(raw: Dict[str, Any]) -> List[Dict[str, Any]]:
        out = []
        for item in (raw or {}).get("vulnerabilities", []):
            cve = item.get("cve", {})
            cid = cve.get("id", "")
            desc = ""
            for d in cve.get("descriptions", []):
                if d.get("lang") == "en":
                    desc = d.get("value", "")
                    break
            score, severity = None, "unknown"
            metrics = cve.get("metrics", {})
            for key in ("cvssMetricV31", "cvssMetricV30", "cvssMetricV2"):
                arr = metrics.get(key)
                if arr:
                    data = arr[0].get("cvssData", {})
                    score = data.get("baseScore")
                    severity = (arr[0].get("baseSeverity") or data.get("baseSeverity") or "unknown")
                    break
            out.append({
                "id": cid, "description": desc[:400], "score": score,
                "severity": str(severity).lower(), "published": cve.get("published", ""),
            })
        return out

    def search_cves(self, keyword: str, limit: int = 10) -> List[Dict[str, Any]]:
        keyword = (keyword or "").strip()
        if not keyword:
            return []
        key = f"search:{keyword.lower()}:{limit}"
        data = self._cached(key)
        if data is None:
            url = f"{NVD_URL}?keywordSearch={urllib.parse.quote(keyword)}&resultsPerPage={limit}"
            raw = self._get_json(url)
            if raw is None:
                return []
            data = self._parse_nvd(raw)
            self._store(key, data)
        self._annotate_kev(data)
        return data

    def _annotate_kev(self, cves: List[Dict[str, Any]]) -> None:
        kev = self.load_kev()
        for c in cves:
            c["kev"] = c.get("id", "").upper() in kev

    def recent_cves(self, days: int = 7, keyword: str = "", limit: int = 20) -> List[Dict[str, Any]]:
        end = time.gmtime()
        start = time.gmtime(time.time() - days * 86400)
        def fmt(t):
            return time.strftime("%Y-%m-%dT%H:%M:%S.000", t)
        key = f"recent:{days}:{keyword.lower()}:{limit}"
        data = self._cached(key)
        if data is None:
            url = (f"{NVD_URL}?pubStartDate={fmt(start)}&pubEndDate={fmt(end)}"
                   f"&resultsPerPage={limit}")
            if keyword:
                url += f"&keywordSearch={urllib.parse.quote(keyword)}"
            raw = self._get_json(url)
            if raw is None:
                return []
            data = self._parse_nvd(raw)
            self._store(key, data)
        self._annotate_kev(data)
        return data

    # ---------- CISA KEV ----------

    def load_kev(self, force: bool = False) -> Dict[str, Any]:
        if self._kev and not force and (time.time() - self._kev.get("ts", 0)) < 86400:
            return self._kev.get("data", {})
        raw = self._get_json(KEV_URL, timeout=40)
        if raw is None:
            return self._kev.get("data", {})
        data = {}
        for v in raw.get("vulnerabilities", []):
            cid = v.get("cveID")
            if cid:
                data[cid] = {
                    "vendor": v.get("vendorProject", ""),
                    "product": v.get("product", ""),
                    "name": v.get("vulnerabilityName", ""),
                    "date_added": v.get("dateAdded", ""),
                    "ransomware": v.get("knownRansomwareCampaignUse", ""),
                }
        self._kev = {"ts": time.time(), "data": data}
        self._save_json(self.kev_path, self._kev)
        return data

    def is_kev(self, cve_id: str) -> bool:
        return cve_id.upper() in self.load_kev()

    # ---------- enrichment ----------

    def enrich_findings(self, findings: List[Dict[str, Any]], max_per_finding: int = 5) -> List[Dict[str, Any]]:
        """Attach live CVE intelligence to each finding (in place)."""
        kev = self.load_kev()
        for f in findings:
            product = (f.get("product") or "").strip()
            version = (f.get("version") or "").strip()
            service = (f.get("service") or "").strip()
            query = " ".join(x for x in (product, version) if x) or service
            if not query:
                continue
            cves = self.search_cves(query, limit=max_per_finding)
            if not cves:
                continue
            for c in cves:
                c["kev"] = c["id"].upper() in kev
            # prioritise KEV then CVSS score
            cves.sort(key=lambda c: (not c.get("kev"), -(c.get("score") or 0)))
            f["live_cves"] = cves
        return findings

    def status(self) -> Dict[str, Any]:
        kev = self.load_kev()
        return {
            "cache_entries": len(self._cache),
            "cache_hours": self.cache_seconds // 3600,
            "has_api_key": bool(self.api_key),
            "kev_count": len(kev),
            "sources": ["NVD API 2.0", "CISA KEV"],
        }
