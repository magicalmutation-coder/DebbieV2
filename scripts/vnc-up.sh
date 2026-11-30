#!/bin/bash
# Bring up the virtual display used only for the Copilot sign-in window.
# Idempotent: safe to call when it is already running. Starts a watcher that
# takes it down again once the sign-in finishes.
set -e

mkdir -p /data/logs

# A crashed Chromium leaves these behind and the next launch refuses to start.
rm -f /data/copilot-session/profile/SingletonLock \
      /data/copilot-session/profile/SingletonCookie \
      /data/copilot-session/profile/SingletonSocket 2>/dev/null || true

if ! pgrep -f 'Xvfb :99' > /dev/null 2>&1; then
  Xvfb :99 -screen 0 1280x900x24 -nolisten tcp > /data/logs/xvfb.log 2>&1 &
  sleep 1
fi

if ! pgrep -x x11vnc > /dev/null 2>&1; then
  if [ -n "${PA_VNC_PASSWORD:-}" ]; then
    x11vnc -storepasswd "$PA_VNC_PASSWORD" /data/.vncpass > /dev/null 2>&1
    x11vnc -display :99 -forever -shared -rfbauth /data/.vncpass \
      -rfbport 5900 -listen 0.0.0.0 > /data/logs/x11vnc.log 2>&1 &
  else
    x11vnc -display :99 -forever -shared -nopw \
      -rfbport 5900 -listen 0.0.0.0 > /data/logs/x11vnc.log 2>&1 &
  fi
fi

if ! pgrep -f 'websockify.*6080' > /dev/null 2>&1; then
  websockify --web /usr/share/novnc 6080 127.0.0.1:5900 \
    > /data/logs/novnc.log 2>&1 &
fi

# One watcher, not one per click.
if ! pgrep -f 'vnc-watch.sh' > /dev/null 2>&1; then
  nohup /usr/local/bin/vnc-watch.sh > /data/logs/vnc-watch.log 2>&1 &
fi

echo "vnc up"
