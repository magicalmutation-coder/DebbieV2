"""parun - run a python app's entry script with a usable sys.path.

The shipped runtime (vendor\\python) is a redistributable build with a
python313._pth file, and that file switches off both PYTHONPATH and the current
directory on sys.path. Without this launcher an app could not import its own
neighbouring modules, let alone tools\\paserve, and the failure looks like a
missing package rather than a path rule.

    python tools\\parun.py app.py [args...]

The app folder (the working directory python-apps.psm1 sets) and this tools
folder are put on sys.path, then the entry script runs as __main__ exactly as if
it had been started directly.
"""

import os
import runpy
import sys


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("parun: usage: parun.py <entry.py> [args...]\n")
        return 2
    entry = os.path.abspath(argv[1])
    if not os.path.exists(entry):
        sys.stderr.write("parun: no such entry script: %s\n" % entry)
        return 2

    appdir = os.path.dirname(entry)
    tools = os.path.dirname(os.path.abspath(__file__))
    for path in (appdir, tools):
        if path not in sys.path:
            sys.path.insert(0, path)

    sys.argv = [entry] + list(argv[2:])
    runpy.run_path(entry, run_name="__main__")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
