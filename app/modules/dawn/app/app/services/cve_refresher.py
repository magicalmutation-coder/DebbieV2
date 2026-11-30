import logging
import threading
import time

from app.services.cve_service import CveService
from app.services.settings_manager import SettingsManager

logger = logging.getLogger(__name__)


def _parse_keywords(raw):
    seen = set()
    out = []
    for part in str(raw or "").split(","):
        kw = part.strip()
        if not kw:
            continue
        key = kw.lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(kw)
    return out


def _refresh_once(data_dir, default_cache_hours, keywords, recent_days, limit):
    scan_cfg = SettingsManager(data_dir).get_scan_config()
    svc = CveService(
        data_dir,
        api_key=scan_cfg.get("nvd_api_key", ""),
        cache_hours=scan_cfg.get("cve_cache_hours", default_cache_hours),
    )
    svc.load_kev(force=True)
    svc.recent_cves(days=recent_days, keyword="", limit=limit)
    for kw in keywords:
        svc.search_cves(kw, limit=limit)


def start_cve_refresh_worker(app):
    cfg = app.config
    if not cfg.get("CVE_REFRESH_ENABLED", True):
        logger.info("[cve-refresh] disabled")
        return None

    if app.extensions.get("cve_refresh_thread"):
        return app.extensions.get("cve_refresh_thread")

    data_dir = cfg.get("DATA_DIR")
    interval = int(cfg.get("CVE_REFRESH_INTERVAL_SEC", 21600))
    initial_delay = int(cfg.get("CVE_REFRESH_INITIAL_DELAY_SEC", 45))
    recent_days = int(cfg.get("CVE_REFRESH_RECENT_DAYS", 7))
    limit = int(cfg.get("CVE_REFRESH_LIMIT", 20))
    keywords = _parse_keywords(cfg.get("CVE_REFRESH_KEYWORDS", ""))

    stop_event = threading.Event()

    def _loop():
        logger.info(
            "[cve-refresh] started interval=%ss delay=%ss keywords=%s",
            interval,
            initial_delay,
            ",".join(keywords) if keywords else "(none)",
        )
        if initial_delay > 0:
            stop_event.wait(initial_delay)

        while not stop_event.is_set():
            t0 = time.time()
            try:
                _refresh_once(
                    data_dir=data_dir,
                    default_cache_hours=24,
                    keywords=keywords,
                    recent_days=recent_days,
                    limit=limit,
                )
                logger.info("[cve-refresh] completed in %.1fs", time.time() - t0)
            except Exception as exc:
                logger.warning("[cve-refresh] failed: %s", exc)
            if stop_event.wait(interval):
                break

    t = threading.Thread(target=_loop, daemon=True, name="dawn-cve-refresh")
    t.start()

    app.extensions["cve_refresh_thread"] = t
    app.extensions["cve_refresh_stop"] = stop_event
    return t
