import re
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

logger = logging.getLogger(__name__)

# nmap output line:  139/tcp   open  netbios-ssn Windows 7 ...
_NMAP_LINE = re.compile(
    r"^\s*(\d{1,5})/(tcp|udp)\s+(open|open\|filtered)\s+([a-zA-Z0-9_\-\.]+)\s*(.*)$",
    re.MULTILINE,
)
_CVE_RE = re.compile(r"CVE-\d{4}-\d{4,7}", re.IGNORECASE)
_MODULE_RE = re.compile(r"exploit/[a-zA-Z0-9_\-/]+")
_SEARCHSPLOIT_RE = re.compile(r"searchsploit\s+([^\n]+)", re.IGNORECASE)

# Map a service name to a coarse product key for fingerprinting
_SERVICE_ALIASES = {
    "microsoft-ds": "smb",
    "netbios-ssn": "smb",
    "ms-wbt-server": "rdp",
    "http-proxy": "http",
    "ssl/http": "https",
}


class WalkthroughImporter:
    """Convert prose CTF walkthroughs into seed exploitation playbooks.

    Strategy:
      1. Parse each walkthrough for nmap service lines, CVEs and Metasploit modules.
      2. Cross-reference modules against services mentioned in the same document.
      3. Validate each module against the live Metasploit instance.
      4. Store validated (service -> module) pairs as seed playbooks.
    """

    def __init__(self, corpus_dir, playbook_store, metasploit_service, rag_service=None):
        self.corpus_dir = Path(corpus_dir)
        self.store = playbook_store
        self.msf = metasploit_service
        self.rag = rag_service

    def _services(self, text: str) -> List[Dict[str, str]]:
        """Extract distinct services from nmap-style lines."""
        found = {}
        for m in _NMAP_LINE.finditer(text):
            port, proto, state, service, rest = m.groups()
            svc = service.lower()
            base = _SERVICE_ALIASES.get(svc, svc)
            if base not in found:
                product = (rest or "").strip()
                # First meaningful token of the version column as product hint
                product_key = ""
                if product:
                    product_key = re.split(r"[\s\-/]", product)[0].lower()
                    if not product_key.isalpha() or len(product_key) < 3:
                        product_key = ""
                found[base] = {"service": base, "product": product_key, "version": ""}
        return list(found.values())

    def _modules(self, text: str) -> List[str]:
        mods = []
        seen = set()
        for m in _MODULE_RE.findall(text):
            mod = m.rstrip("/.,);:")
            parts = mod.split("/")
            # Need at least exploit/platform/family/name
            if len(parts) < 4:
                continue
            family = parts[2].lower()
            # Skip generic handlers and post-exploitation local modules
            if family in ("handler", "local", "script"):
                continue
            if any(x in mod for x in ("multi/handler", "multi/script/web_delivery", "/gather/")):
                continue
            if mod not in seen:
                seen.add(mod)
                mods.append(mod)
        return mods

    @staticmethod
    def _module_family(module: str) -> str:
        parts = module.split("/")
        return parts[2].lower() if len(parts) >= 3 else ""

    def _service_matches_family(self, service: str, family: str) -> bool:
        if not family:
            return False
        if family == service:
            return True
        # handle common alias groups
        family_groups = {
            "smb": {"smb", "netbios-ssn", "microsoft-ds"},
            "http": {"http", "https", "http-proxy", "ssl/http"},
            "postgres": {"postgresql", "postgres"},
            "mysql": {"mysql", "mariadb"},
            "ssh": {"ssh"},
            "ftp": {"ftp"},
        }
        for key, members in family_groups.items():
            if family == key and service in members:
                return True
        return False

    def analyze_file(self, path: Path) -> Dict[str, Any]:
        text = path.read_text(encoding="utf-8", errors="replace")
        return {
            "source": path.name,
            "services": self._services(text),
            "modules": self._modules(text),
            "cves": sorted(set(c.upper() for c in _CVE_RE.findall(text) if not c.upper().startswith("CVE-0000"))),
            "searchsploit": [s.strip() for s in _SEARCHSPLOIT_RE.findall(text)][:5],
            "text": text,
        }

    def scan(self) -> List[Dict[str, Any]]:
        """Analyze all corpus files without importing."""
        if not self.corpus_dir.exists():
            return []
        results = []
        files = sorted(list(self.corpus_dir.glob("*.txt")) + list(self.corpus_dir.glob("*.md")))
        for path in files:
            try:
                results.append(self.analyze_file(path))
            except Exception as e:
                logger.warning(f"Failed to analyze {path.name}: {e}")
        return results

    def _snippet(self, text: str, needle: str, radius: int = 400) -> str:
        idx = text.find(needle)
        if idx < 0:
            return ""
        start = max(0, idx - radius)
        end = min(len(text), idx + len(needle) + radius)
        return text[start:end].replace("\n", " ").strip()

    def import_playbooks(self, progress_callback=None) -> Dict[str, Any]:
        """Extract and store seed playbooks from the corpus."""
        analyses = self.scan()
        created = []
        skipped = []
        validated_cache: Dict[str, bool] = {}

        for a in analyses:
            services = a["services"]
            modules = a["modules"]
            if not services or not modules:
                continue

            for module in modules:
                if module not in validated_cache:
                    validated_cache[module] = self.msf.module_exists(module)
                if not validated_cache[module]:
                    skipped.append({"source": a["source"], "module": module, "reason": "module_not_found"})
                    continue

                family = self._module_family(module)
                matched = [s for s in services if self._service_matches_family(s["service"], family)]
                if not matched:
                    skipped.append({"source": a["source"], "module": module, "reason": f"no service matched family '{family}'"})
                    continue

                # Associate the module with the services whose family matches
                for svc in matched:
                    finding = {
                        "service": svc["service"],
                        "product": svc.get("product", ""),
                        "version": svc.get("version", ""),
                    }
                    ref = self._snippet(a["text"], module)
                    self.store.promote(
                        finding,
                        module,
                        payload_preference="auto",
                        options={},
                        origin=f"walkthrough:{a['source']}",
                        reference=ref,
                        seed=True,
                    )
                    created.append({
                        "source": a["source"],
                        "service": svc["service"],
                        "product": svc.get("product", ""),
                        "module": module,
                        "cves": a.get("cves", []),
                    })
                    if progress_callback:
                        progress_callback(f"Imported {module} for {svc['service']} (from {a['source']})")

        return {
            "documents_scanned": len(analyses),
            "documents_with_techniques": len({c["source"] for c in created}),
            "playbooks_created": len(created),
            "invalid_modules_skipped": len(skipped),
            "created": created,
            "skipped": skipped[:50],
        }
