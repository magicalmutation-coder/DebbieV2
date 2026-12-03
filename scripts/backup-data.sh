#!/bin/bash
# Backup the DebbieV2 state that cannot be re-created: settings, the run
# transcripts, the player and game databases, the WhatsApp link (so a restore
# does not need a QR re-scan), Caddy's certificates and the installed apps.
#
#   scripts/backup-data.sh [out-dir] [keep]
#
# Runs on the host and reads the container's /data volume, because that is where
# everything lives. Ollama's models are 6.7 GB of re-downloadable weights and the
# Piper voices are 60-110 MB each, so both are left out: a backup is ~20 MB, not
# 7 GB.
#
# SQLite is copied with `.backup`, not tarred: a live database tarred mid-write
# is a database that fails to open. That is the whole reason this is a script.
set -euo pipefail

OUT="${1:-/home/operator/backups/debbiev2}"
KEEP="${2:-7}"
CONT="${PA_CONTAINER:-debbiev2}"
STAMP="$(date -u +%Y%m%d-%H%M%S)"

mkdir -p "$OUT"

# Build a staging tree inside the container, then one tarball.
docker exec "$CONT" sh -c '
set -e
rm -rf /tmp/bk && mkdir -p /tmp/bk
cd /data
for item in *; do
  case "$item" in
    ollama) continue ;;                 # model weights: re-downloadable
    copilot-session) continue ;;        # a browser profile, not state
    media) mkdir -p /tmp/bk/media
           for m in media/*; do
             case "$m" in media/piper-voices|media/tts) continue ;; esac
             cp -a "$m" /tmp/bk/media/ 2>/dev/null || true
           done
           continue ;;
  esac
  cp -a "$item" /tmp/bk/ 2>/dev/null || true
done

# Consistent snapshots of the live databases, replacing the copied files.
for db in jobs/runs.db jobs/games.db jobs/memories.db starlanes/starlanes.db; do
  [ -f "/data/$db" ] || continue
  sqlite3 "/data/$db" ".backup /tmp/bk/$db"
done
rm -f /tmp/bk/jobs/*.db-wal /tmp/bk/jobs/*.db-shm /tmp/bk/starlanes/*.db-wal /tmp/bk/starlanes/*.db-shm

tar -czf /tmp/bk.tar.gz -C /tmp/bk .
'

docker cp "$CONT:/tmp/bk.tar.gz" "$OUT/state-$STAMP.tar.gz" >/dev/null
docker exec "$CONT" sh -c 'rm -rf /tmp/bk /tmp/bk.tar.gz'

# Keep the newest $KEEP, delete the rest. Sorted by name, which is the timestamp.
ls -1t "$OUT"/state-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do
  rm -f "$old"
done

SIZE=$(du -h "$OUT/state-$STAMP.tar.gz" | cut -f1)
COUNT=$(ls -1 "$OUT"/state-*.tar.gz 2>/dev/null | wc -l)
echo "backup: $OUT/state-$STAMP.tar.gz ($SIZE), $COUNT kept"
