#!/bin/bash
# Install the host-side sandbox service. Run on the host that runs Docker.
#
#   bash scripts/install-sandbox-service.sh
#
# It copies sandbox-service.py to /home/operator/pa-sandbox, creates a token in
# /home/operator/.config/pa-sandbox.env on first run, installs the systemd unit and
# starts it. Prints the token: put it in the dashboard .env as
# PA_SANDBOX_TOKEN, and the same value is read by the agent container.
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
DEST=/home/operator/pa-sandbox
ENVFILE=/home/operator/.config/pa-sandbox.env
UNIT=/etc/systemd/system/pa-sandbox.service

mkdir -p "$DEST" "$(dirname "$ENVFILE")"
cp "$HERE/sandbox-service.py" "$DEST/sandbox-service.py"

if [ ! -f "$ENVFILE" ]; then
  TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(24))')
  # Bind the Docker bridge address: the agent container reaches it as
  # host.docker.internal, while 127.0.0.1 would only be visible on the host.
  cat > "$ENVFILE" <<EOF
PA_SANDBOX_TOKEN=$TOKEN
PA_SANDBOX_PORT=7799
PA_SANDBOX_BIND=172.17.0.1
EOF
  chmod 600 "$ENVFILE"
  echo "created $ENVFILE"
else
  echo "keeping existing $ENVFILE"
fi

install -m 0644 "$HERE/pa-sandbox.service" "$UNIT"
systemctl daemon-reload
systemctl enable pa-sandbox >/dev/null 2>&1 || true
systemctl restart pa-sandbox

sleep 1
systemctl --no-pager --lines=5 status pa-sandbox || true
echo
echo "PA_SANDBOX_TOKEN=$(grep -oE 'PA_SANDBOX_TOKEN=.*' "$ENVFILE" | cut -d= -f2)"
