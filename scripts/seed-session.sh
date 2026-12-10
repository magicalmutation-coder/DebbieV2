#!/bin/bash
# One-time migration of the signed-in Copilot bridge session from the old
# copilot-bridge volume into DebbieV2's persistent state volume.
# Safe to re-run: it only copies files that are missing in the destination.
set -e

docker volume inspect app_copilot-session >/dev/null 2>&1 || {
  echo "source volume app_copilot-session not found" >&2; exit 1; }
docker volume inspect debbiev2_debbiev2-state >/dev/null 2>&1 || {
  echo "run 'docker compose up -d --build' once before seeding" >&2; exit 1; }

docker run --rm \
  -v app_copilot-session:/src:ro \
  -v debbiev2_debbiev2-state:/dst \
  alpine sh -c 'mkdir -p /dst/copilot-session && cp -an /src/. /dst/copilot-session/'

echo "Session seeded. Files now in the V2 volume:"
docker run --rm -v debbiev2_debbiev2-state:/dst alpine ls -la /dst/copilot-session
