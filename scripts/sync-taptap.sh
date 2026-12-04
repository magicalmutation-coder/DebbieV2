#!/bin/bash
# Copy the Tap-Tap repo into this image's build context.
#
# Tap-Tap lives in its own repository (magical-mutation-adventure) and is two
# applications plus a database: a Next.js UI, a socket.io game server, and MySQL.
# The agent image ships all of it so one container is the whole product, which is
# the same reason StarLanes is synced in rather than bind mounted.
#
#   scripts/sync-taptap.sh [repo-dir]
#
# What is left out, and why:
#   .git, node_modules, .next   the image builds its own for its own Node
#   .env, server/config.json    secrets; the entrypoint writes config.json from
#                               the container's own environment instead
#   *.db*                       a save file is state, not a package
#   android, wtf-client          the APK and a stray extracted layer; the web game
#                               does not need either
#   tools                       the map editor and its 104 MB of map data; the
#                               game reads the built map, not the editor's source
#
# The copy is gitignored and dockerignored, exactly like games/starlanes.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:-$HOME/magical-mutation-adventure}"
DST="$HERE/games/taptap"

if [ ! -f "$SRC/package.json" ]; then
  echo "sync-taptap: no package.json in $SRC" >&2
  exit 1
fi
if [ ! -f "$SRC/server/package.json" ]; then
  echo "sync-taptap: no server/package.json in $SRC" >&2
  exit 1
fi

mkdir -p "$DST"
rsync -a --delete \
  --exclude '.git' \
  --exclude 'node_modules' \
  --exclude '.next' \
  --exclude 'coverage' \
  --exclude '.env' \
  --exclude 'server/config.json' \
  --exclude '*.db' \
  --exclude '*.db-wal' \
  --exclude '*.db-shm' \
  --exclude 'android' \
  --exclude 'wtf-client' \
  --exclude 'tools' \
  --exclude '.circleci' \
  --exclude '.github' \
  --exclude 'docs' \
  "$SRC"/ "$DST"/

echo "sync-taptap: $SRC -> $DST"
echo "  files: $(find "$DST" -type f | wc -l), size: $(du -sh "$DST" | cut -f1)"
