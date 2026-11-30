from flask import Blueprint, current_app, jsonify, request
from app.services.audit_log import AuditLog
from app.services.scope_guard import ScopeGuard
from app.services.settings_manager import SettingsManager
from app.services.provider_detector import detect_provider
from app.services.policy import exploit_enabled

settings_bp = Blueprint("settings", __name__)


def _get_settings_manager() -> SettingsManager:
    return SettingsManager(current_app.config["DATA_DIR"])


@settings_bp.route("/settings", methods=["GET"])
def get_settings():
    manager = _get_settings_manager()
    return jsonify(manager.get())


@settings_bp.route("/settings/lhost", methods=["GET"])
def get_lhost_status():
    """Report the callback address Dawn would use and how it was resolved."""
    from app.services.net_utils import detect_lhost, lhost_warning

    manager = _get_settings_manager()
    configured = str(manager.get_scan_config().get("lhost", "") or "")
    lhost, source = detect_lhost(configured, target=str(request.args.get("target", "") or ""))
    return jsonify({
        "lhost": lhost,
        "source": source,
        "configured": configured,
        "auto": source != "setting",
        "warning": lhost_warning(lhost, source),
        "lport_range_start": int(manager.get_scan_config().get("lport_range_start", 4444)),
        "lport_range_size": int(manager.get_scan_config().get("lport_range_size", 200)),
    })


@settings_bp.route("/settings", methods=["PUT"])
def update_settings():
    manager = _get_settings_manager()
    before = manager.get_scan_config()
    data = request.get_json(silent=True) or {}
    result = manager.update(data)
    after = manager.get_scan_config()
    # Scope and exploitation are operator decisions.  Every change is written
    # down with the before and after values, not merely applied: that row is
    # what a client asks for when they want to know who widened the boundary.
    log = AuditLog(current_app.config["DATA_DIR"])
    for field in ("scope_allow", "scope_deny", "scope_unrestricted"):
        if before.get(field) != after.get(field):
            log.record("operator", "scope_change", field=field,
                       before=before.get(field), after=after.get(field))
    if exploit_enabled(before) != exploit_enabled(after):
        log.record("operator", "exploit_toggle",
                   before=exploit_enabled(before), after=exploit_enabled(after))
    return jsonify(result)


@settings_bp.route("/settings/policy", methods=["GET"])
def get_policy():
    """The effective policy: what the guard will enforce right now."""
    cfg = _get_settings_manager().get_scan_config()
    return jsonify({**ScopeGuard(cfg).status(), "exploit_enabled": exploit_enabled(cfg)})


@settings_bp.route("/settings/detect/<provider_id>", methods=["POST"])
def detect_models(provider_id):
    manager = _get_settings_manager()
    settings = manager.get()

    provider = settings.get("providers", {}).get(provider_id)
    if not provider:
        return jsonify({"error": f"Unknown provider: {provider_id}"}), 400

    result = detect_provider(
        provider_id,
        provider.get("base_url", ""),
        provider.get("api_key", "")
    )

    manager.update({
        "providers": {
            provider_id: {
                "detected": result["detected"],
                "available_models": result["available_models"]
            }
        }
    })

    return jsonify({
        "provider_id": provider_id,
        "detected": result["detected"],
        "available_models": result["available_models"]
    })


@settings_bp.route("/settings/detect-all", methods=["POST"])
def detect_all():
    manager = _get_settings_manager()
    settings = manager.get()
    results = {}

    for provider_id, provider in settings.get("providers", {}).items():
        if provider.get("requires_api_key") and not provider.get("api_key"):
            results[provider_id] = {"detected": False, "available_models": [], "skipped": True}
            continue

        result = detect_provider(
            provider_id,
            provider.get("base_url", ""),
            provider.get("api_key", "")
        )

        manager.update({
            "providers": {
                provider_id: {
                    "detected": result["detected"],
                    "available_models": result["available_models"]
                }
            }
        })

        results[provider_id] = result

    return jsonify(results)
