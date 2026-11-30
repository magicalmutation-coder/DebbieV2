import os
from pathlib import Path


# The Dawn root (this file lives in <root>\app\config.py).  Every default path
# below is absolute and derived from it, because poweragent launches the app
# with its own working directory and `vendor\python`._pth keeps the cwd off
# sys.path.  A relative "/data/scans" (the Docker volume path) would silently
# write nowhere on Windows.
DAWN_ROOT = Path(__file__).resolve().parent.parent


def _env_path(name: str):
    value = os.environ.get(name)
    return Path(value) if value else None


class Config:
    # Scan reports, settings.json, audit/, playbooks/ and the run store all live
    # here.  poweragent sets PA_APP_DATA to `jobs\apps\dawn`, so an app restart,
    # a dashboard upgrade or a reinstall does not lose evidence.
    DATA_DIR = _env_path("DATA_DIR") or _env_path("PA_APP_DATA") or (DAWN_ROOT / "data")

    NMAP_TIMEOUT = int(os.environ.get("NMAP_TIMEOUT", "900"))
    RAG_CORPUS_DIR = _env_path("RAG_CORPUS_DIR") or (DAWN_ROOT / "rag_corpus")
    EXPLOITDB_CSV = _env_path("EXPLOITDB_CSV") or (DAWN_ROOT / "exploitdb_data" / "files_exploits.csv")
    # New Dawn modules written by the operator (or by the app at their request)
    # live in the workspace, not in the package: they survive an upgrade and are
    # covered by a backup.  A module is a .py file with register(app).
    WORKSPACE_MODULES_DIR = _env_path("DAWN_MODULES_DIR") or (
        DAWN_ROOT.parents[2] / "workspace" / "dawn" / "modules"
    )
    THIRD_PARTY_DIR = os.environ.get("THIRD_PARTY_DIR", str(DAWN_ROOT / "third_party"))
    LOG_LEVEL = os.environ.get("LOG_LEVEL", "INFO")
    CVE_REFRESH_ENABLED = os.environ.get("CVE_REFRESH_ENABLED", "true").strip().lower() in ("1", "true", "yes", "on")
    CVE_REFRESH_INTERVAL_SEC = max(300, int(os.environ.get("CVE_REFRESH_INTERVAL_SEC", "21600")))
    CVE_REFRESH_INITIAL_DELAY_SEC = max(0, int(os.environ.get("CVE_REFRESH_INITIAL_DELAY_SEC", "45")))
    CVE_REFRESH_KEYWORDS = os.environ.get("CVE_REFRESH_KEYWORDS", "php2shell,php,wordpress,apache,nginx,openssl")
    CVE_REFRESH_RECENT_DAYS = max(1, min(90, int(os.environ.get("CVE_REFRESH_RECENT_DAYS", "7"))))
    CVE_REFRESH_LIMIT = max(1, min(50, int(os.environ.get("CVE_REFRESH_LIMIT", "20"))))
