#!/bin/bash
# Close the sign-in display. The next "connect Copilot" starts it again.
pkill -f 'websockify.*6080' > /dev/null 2>&1 || true
pkill -f 'vnc-watch.sh' > /dev/null 2>&1 || true
pkill -x x11vnc > /dev/null 2>&1 || true
pkill -f 'Xvfb :99' > /dev/null 2>&1 || true
echo "vnc down"
