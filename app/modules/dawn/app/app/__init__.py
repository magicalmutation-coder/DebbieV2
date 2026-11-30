from flask import Flask

from .config import Config
from .api.scan import scan_bp
from .api.agent import agent_bp
from .api.report import report_bp
from .api.web import web_bp
from .api.settings import settings_bp
from .api.exploit import exploit_bp
from .api.swarm import swarm_bp
from .api.ctf import ctf_bp
from .api.resources import resources_bp
from .services.cve_refresher import start_cve_refresh_worker


def _load_workspace_modules(app: Flask) -> None:
    """Load operator modules from workspace\dawn\modules.

    One .py file per module, exposing `register(app)`.  It is an extension
    point, not a policy bypass: a module that scans or exploits must still call
    ScopeGuard / MetasploitService.run_exploit, which is where the allow/deny
    list and the operator's exploit switch are enforced.  A broken module is
    logged and skipped so it cannot take the app down.
    """
    import importlib.util
    from pathlib import Path

    folder_raw = str(app.config.get("WORKSPACE_MODULES_DIR") or "")
    if not folder_raw:
        return
    folder = Path(folder_raw)
    try:
        folder.mkdir(parents=True, exist_ok=True)
    except Exception:
        return
    for path in sorted(folder.glob("*.py")):
        if path.name.startswith("_"):
            continue
        try:
            spec = importlib.util.spec_from_file_location("dawn_ext_" + path.stem, path)
            if spec is None or spec.loader is None:
                continue
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            register = getattr(module, "register", None)
            if callable(register):
                register(app)
                app.logger.info("Dawn: loaded workspace module %s", path.name)
        except Exception as exc:
            app.logger.warning("Dawn: workspace module %s failed: %s", path.name, exc)


def create_app() -> Flask:
    app = Flask(__name__)
    app.config.from_object(Config)

    app.register_blueprint(scan_bp, url_prefix="/api")
    app.register_blueprint(agent_bp, url_prefix="/api")
    app.register_blueprint(report_bp, url_prefix="/api")
    app.register_blueprint(settings_bp, url_prefix="/api")
    app.register_blueprint(exploit_bp, url_prefix="/api")
    app.register_blueprint(swarm_bp, url_prefix="/api")
    app.register_blueprint(ctf_bp, url_prefix="/api")
    app.register_blueprint(resources_bp, url_prefix="/api")
    app.register_blueprint(web_bp)

    _load_workspace_modules(app)
    start_cve_refresh_worker(app)

    return app
