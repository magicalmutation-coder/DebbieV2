#!/bin/bash
# Copy the StarLanes repo into this image's build context.
#
# The game lives in its own repository (starlanes), and the agent image ships it
# so one container is the whole product. A copy is used rather than a bind mount
# because the point of the image is that it can be moved: a mount would leave the
# game on the host it was built on.
#
#   scripts/sync-starlanes.sh [repo-dir]
#
# The copy is gitignored and dockerignored; node_modules is deliberately NOT
# synced - the image rebuilds it for its own Node (better-sqlite3 is native).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:-$HOME/starlanes}"
DST="$HERE/games/starlanes"

if [ ! -f "$SRC/package.json" ]; then
  echo "sync-starlanes: no package.json in $SRC" >&2
  exit 1
fi

mkdir -p "$DST"
rsync -a --delete \
  --exclude '.git' \
  --exclude 'node_modules' \
  --exclude 'data' \
  --exclude '*.db' \
  --exclude '*.db-wal' \
  --exclude '*.db-shm' \
  --exclude 'coverage' \
  --exclude 'tests' \
  "$SRC"/ "$DST"/

echo "sync-starlanes: $SRC -> $DST"
echo "  files: $(find "$DST" -type f | wc -l), size: $(du -sh "$DST" | cut -f1)"
