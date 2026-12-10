#!/bin/bash
# Build a portable bundle: the image, the whole data volume, the compose file and
# the settings. Copy the folder to another machine with Docker and run
# import-portable.sh there.
#
#   scripts/export-portable.sh [out-dir]
#
# What travels: the app, its Python/Node runtimes, Ollama's models, every setting,
# the run history, the player database, the bundled game's saves, the Copilot and
# WhatsApp sessions, installed apps and Caddy's certificates.
#
# What cannot travel: Tailscale (the tailnet name belongs to this device), the
# router's DNS entry, and the host's systemd units. docs/PORTABLE.md lists them.
set -euo pipefail

OUT="${1:-/home/operator/debbiev2-portable}"
VOL="${PA_VOLUME:-debbiev2_debbiev2-state}"
IMAGE="${PA_IMAGE:-debbiev2:local}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

rm -rf "$OUT"
mkdir -p "$OUT"

echo "image  $IMAGE -> image.tar"
docker save "$IMAGE" -o "$OUT/image.tar"

echo "volume $VOL -> state.tar.gz (the slow one, ~7 GB)"
docker run --rm -v "$VOL":/data -v "$OUT":/out --entrypoint sh "$IMAGE" \
  -c 'tar czf /out/state.tar.gz -C /data .'

echo "compose, settings and the scripts the new host needs"
cp "$REPO/docker-compose.yml" "$OUT/docker-compose.yml"
[ -f "$REPO/.env" ] && cp "$REPO/.env" "$OUT/env.original"
cp "$REPO/scripts/import-portable.sh" "$OUT/" 2>/dev/null || true
cp "$REPO/scripts/preflight-target.sh" "$OUT/" 2>/dev/null || true
cp "$REPO/scripts/backup-data.sh" "$OUT/" 2>/dev/null || true
cp "$REPO/scripts/sandbox-service.py" "$OUT/" 2>/dev/null || true
cp "$REPO/docs/PORTABLE.md" "$OUT/" 2>/dev/null || true

# The tarball is written by a container running as root. Leave it readable by the
# operator, or scp from a normal account fails on the one file that matters.
docker run --rm -v "$OUT":/out --entrypoint sh "$IMAGE" \
  -c "chown $(id -u):$(id -g) /out/state.tar.gz /out/image.tar 2>/dev/null || true"

# One line per file, written explicitly: the first version redirected `sha256sum`
# over several names, and a partial run left a SHA256SUMS with only image.tar in
# it - which looks authoritative and verifies nothing.
: > "$OUT/SHA256SUMS"
for f in image.tar state.tar.gz docker-compose.yml env.original; do
  if [ -f "$OUT/$f" ]; then ( cd "$OUT" && sha256sum "$f" >> SHA256SUMS ); fi
done

echo
echo "bundle: $OUT"
du -sh "$OUT"/* | sed 's/^/  /'
