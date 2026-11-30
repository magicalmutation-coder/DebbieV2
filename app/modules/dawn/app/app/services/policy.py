"""One place the scope and exploitation policy is read.

Every entry point - a scan, a swarm campaign, a re-opened session, a module run
out of a report - calls these helpers instead of reading settings itself.  That
is what keeps "no scan without a policy" true even when a new route is added:
it either uses the guard or it uses MetasploitService, and both check here.
"""

from app.config import Config


def current_data_dir():
    try:
        from flask import current_app, has_app_context

        if has_app_context():
            return current_app.config.get("DATA_DIR") or Config.DATA_DIR
    except Exception:
        pass
    return Config.DATA_DIR


def get_scan_config(data_dir=None) -> dict:
    from app.services.settings_manager import SettingsManager

    return SettingsManager(data_dir or current_data_dir()).get_scan_config()


def exploit_enabled(scan_config=None) -> bool:
    """The operator's exploitation switch.  A run cannot set this."""
    cfg = scan_config if scan_config is not None else get_scan_config()
    if "dawn.exploit" in cfg:
        return bool(cfg.get("dawn.exploit"))
    # A settings file written before the toggle existed is off, not on.
    return bool(cfg.get("exploit_enabled", False))


def get_guard(scan_config=None, narrowing=None):
    from app.services.scope_guard import ScopeGuard

    return ScopeGuard(scan_config if scan_config is not None else get_scan_config(), narrowing=narrowing)


def audit(actor: str, action: str, target: str = "", **fields):
    from app.services.audit_log import AuditLog

    return AuditLog(current_data_dir()).record(actor, action, target=target, **fields)
