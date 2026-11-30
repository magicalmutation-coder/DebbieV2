# This script is the entry point poweragent runs (`"runtime": "python"` in
# module.json).  It builds Dawn's Flask app and hands it to paserve, which binds
# loopback on the port the dashboard chose and makes the app believe it is
# mounted at /api/py/dawn/ (so `url_for`, redirects and static files keep the
# session cookie, HSTS and the Tailscale certificate applying).  Running it by
# hand still works: without PA_APP_PORT it falls back to PORT/5000.
import os

from app import create_app


def main():
    application = create_app()
    try:
        from paserve import run  # tools\paserve.py lives beside this app on sys.path
        run(application)
        return
    except ImportError:
        pass
    port = int(os.environ.get("PA_APP_PORT") or os.environ.get("PORT", "5000"))
    host = os.environ.get("BIND_HOST", "127.0.0.1")
    debug = os.environ.get("FLASK_DEBUG", "0") == "1"
    print(f"Starting Dawn API Server on {host}:{port} (debug={debug})")
    # use_reloader must stay off: campaign state lives in-process.
    application.run(host=host, port=port, debug=debug, use_reloader=False, threaded=True)


if __name__ == "__main__":
    main()
