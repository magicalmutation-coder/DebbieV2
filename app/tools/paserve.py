"""paserve - run a WSGI app as a poweragent app.

A poweragent python app is proxied under /api/py/<name>/, so the browser never
leaves the dashboard's origin and the session cookie, HSTS and the Tailscale
certificate keep applying. That means the app must believe it is mounted at that
prefix, or every absolute URL it generates (Flask's url_for, a redirect, a
static asset) will point at the dashboard root and 404.

    from paserve import run
    run(app)                      # Flask, Django, Bottle, anything WSGI

It reads PA_APP_PORT (or PORT) for the port and PA_APP_PREFIX for the mount, both
of which python-apps.psm1 sets, so an app never hard-codes either.

werkzeug is used when it is installed (better logging, threaded, no shutdown
noise) and wsgiref otherwise, so a stdlib-only app needs no install step.
"""

import os
import sys


class PrefixMiddleware(object):
    """Make an app believe it is mounted at PREFIX."""

    def __init__(self, app, prefix=""):
        self.app = app
        self.prefix = (prefix or "").rstrip("/")

    def __call__(self, environ, start_response):
        if not self.prefix:
            return self.app(environ, start_response)
        path = environ.get("PATH_INFO", "") or "/"
        if path == self.prefix or path.startswith(self.prefix + "/"):
            rest = path[len(self.prefix):] or "/"
        else:
            # A request that arrived without the prefix is still served: a
            # health probe from the runtime uses the bare path, and refusing it
            # would make a working app look down.
            rest = path
        environ["SCRIPT_NAME"] = self.prefix
        environ["PATH_INFO"] = rest
        return self.app(environ, start_response)


def _port(default=18100):
    for key in ("PA_APP_PORT", "PORT"):
        v = os.environ.get(key)
        if v:
            try:
                return int(v)
            except ValueError:
                pass
    return default


def run(app, host="127.0.0.1", port=None):
    """Serve a WSGI app on loopback, mounted at PA_APP_PREFIX."""
    port = port or _port()
    prefix = os.environ.get("PA_APP_PREFIX", "")
    wrapped = PrefixMiddleware(app, prefix)
    sys.stderr.write(
        "paserve: serving on http://%s:%d%s\n" % (host, port, prefix or "/")
    )
    sys.stderr.flush()
    try:
        from werkzeug.serving import run_simple

        run_simple(host, port, wrapped, threaded=True, use_reloader=False)
    except ImportError:
        from wsgiref.simple_server import make_server, WSGIRequestHandler

        class Quiet(WSGIRequestHandler):
            def log_message(self, fmt, *args):
                sys.stderr.write("paserve: " + (fmt % args) + "\n")

        httpd = make_server(host, port, wrapped, handler_class=Quiet)
        httpd.serve_forever()


def health_body(name="app"):
    return '{"ok":true,"app":"%s"}' % name
