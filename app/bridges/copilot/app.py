"""Start the OpenAI-compatible Copilot server:

    python app.py            # serves http://127.0.0.1:8099 (set HOST / PORT to override)

To bind a custom host/port from the command line, point uvicorn at the ASGI app:

    uvicorn server.api:app --host 0.0.0.0 --port 8080

The sys.path line matters: the bundled runtime (vendor\\python, built by
build-runtime.ps1) is an *embeddable* Python, and a ._pth file makes it isolated
- the script's own directory is NOT prepended, so `from server import app` fails
with "No module named 'server'". Adding it here makes app.py work under any
interpreter, system or bundled, without a machine-specific PYTHONPATH.
"""

import os
import sys

_here = os.path.dirname(os.path.abspath(__file__))
if _here not in sys.path:
    sys.path.insert(0, _here)

from server import app

if __name__ == "__main__":
    app()  # blocks while uvicorn runs
