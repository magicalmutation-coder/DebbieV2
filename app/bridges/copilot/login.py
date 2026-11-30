r"""Interactive Microsoft sign-in, for any interpreter - including the bundled one.

    python login.py            # sign in (opens Edge)
    python login.py --check    # import check only, no browser

`python -m copilot login` needs the package's parent directory on sys.path. A
normal Python puts the *current directory* there; the embeddable build in
vendor\python is isolated by its ._pth file and does not, so on a self-contained
install that command failed with:

    vendor\\python\\python.exe: No module named copilot

This file inserts its own directory and changes into it, so both commands and
both interpreters behave the same, and `session/token.json` is written beside
the bridge no matter where the script was started from.
"""

import os
import sys

_here = os.path.dirname(os.path.abspath(__file__))
if _here not in sys.path:
    sys.path.insert(0, _here)
os.chdir(_here)

if __name__ == "__main__":
    if "--check" in sys.argv:
        import copilot

        print("copilot import ok:", copilot.__file__)
        raise SystemExit(0)

    from copilot.browser import BrowserCopilot

    BrowserCopilot(headless=False).login()
