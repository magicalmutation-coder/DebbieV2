#!/bin/bash
# Restore a portable bundle on another machine that has Docker.
#
#   ./import-portable.sh [--yes]
#
# It handles the three things that break a naive copy:
#   1. PA_LAN_IP defaults to the OLD box's address, so a new host cannot bind
#      :80/:443/:3100 and compose fails. Detected here, written into .env.
#   2. The app is usually pointed at a HOST Ollama (host.docker.internal). A new
#      device may not run one - then every model call fails. If no host engine
#      answers, this switches to the bundled engine, whose models are in the
#      volume you just restored.
#   3. It waits for /api/auth/state rather than "dashboard 200": Caddy answers
#      before the app does, which reads as "up" while everything 502s.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VOL="${PA_VOLUME:-debbiev2_debbiev2-state}"
IMAGE="${PA_IMAGE:-debbiev2:local}"
ASSUME_YES="${1:-}"

cd "$HERE"
[ -f image.tar ] || { echo "no image.tar in $HERE" >&2; exit 1; }
[ -f state.tar.gz ] || { echo "no state.tar.gz in $HERE" >&2; exit 1; }

if [ "$ASSUME_YES" != "--yes" ]; then
  echo "This will load $IMAGE and create the volume '$VOL' from state.tar.gz."
  echo "An existing volume of that name is reused - existing data wins over the bundle."
  printf 'Continue? [y/N] '
  read -r a
  [ "$a" = "y" ] || [ "$a" = "Y" ] || exit 1
fi

echo "== image"
docker load -i image.tar | tail -1

echo "== volume"
if docker volume ls --format '{{.Name}}' | grep -qx "$VOL"; then
  echo "   $VOL already exists - leaving its data alone"
else
  docker volume create "$VOL" >/dev/null
  docker run --rm -v "$VOL":/data -v "$HERE":/bundle --entrypoint sh "$IMAGE" \
    -c 'tar xzf /bundle/state.tar.gz -C /data'
  echo "   restored"
fi

echo "== settings"
if [ -f .env ]; then
  echo "   .env already here - not overwriting"
else
  cp env.original .env
fi

# 1. the LAN address this machine actually owns
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
if [ -z "${LAN_IP:-}" ]; then LAN_IP="127.0.0.1"; fi
if grep -q '^PA_LAN_IP=' .env; then
  sed -i "s|^PA_LAN_IP=.*|PA_LAN_IP=$LAN_IP|" .env
else
  printf '\nPA_LAN_IP=%s\n' "$LAN_IP" >> .env
fi
echo "   PA_LAN_IP=$LAN_IP"

# 2. is there a host Ollama? If not, use the bundled engine (models came in the volume)
if curl -fsS --max-time 3 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  echo "   host Ollama found - keeping the host engine"
  sed -i 's|^PA_OLLAMA_IN_CONTAINER=.*|PA_OLLAMA_IN_CONTAINER=0|' .env 2>/dev/null || true
  sed -i 's|^PA_OLLAMA_HOST=.*|PA_OLLAMA_HOST=http://host.docker.internal:11434|' .env 2>/dev/null || true
else
  echo "   no host Ollama - using the bundled engine and the models in the volume"
  sed -i 's|^PA_OLLAMA_IN_CONTAINER=.*|PA_OLLAMA_IN_CONTAINER=1|' .env 2>/dev/null || true
  sed -i 's|^PA_OLLAMA_HOST=.*|PA_OLLAMA_HOST=http://127.0.0.1:11434|' .env 2>/dev/null || true
fi

echo "== start"
docker compose up -d

echo "== waiting for the app (Caddy answers before it does)"
code=000
for _ in $(seq 1 90); do
  code=$(docker exec "${PA_CONTAINER:-debbiev2}" curl -s -o /dev/null -w '%{http_code}' --max-time 4 \
          http://127.0.0.1:7795/api/auth/state 2>/dev/null || echo 000)
  case "$code" in 200|401) break ;; esac
  sleep 2
done
if [ "$code" = "200" ] || [ "$code" = "401" ]; then
  echo "   app is up"
else
  echo "   the app did not answer - docker logs ${PA_CONTAINER:-debbiev2}" >&2
  exit 1
fi

echo
echo "Open:  http://$LAN_IP:7795"
echo "       http://$LAN_IP:3100     (the game, if StarLanes is installed)"
echo
echo "Not restored by this script (host-side): the tailnet name, the router's DNS"
echo "entries, the sandbox service and the backup timer. docs/PORTABLE.md lists"
echo "what each one costs and how to put it back."
