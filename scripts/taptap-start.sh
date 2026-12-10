#!/bin/bash
# Run Tap-Tap inside this container: MariaDB, the game server, and the UI.
#
# Called by entrypoint.sh in a restart loop, and only while the app is installed
# (/app/modules/taptap). One container, one volume - the same arrangement as
# StarLanes, and the reason the three separate wtf-* services are retired.
#
# Everything that persists lives in /data/taptap:
#   mysql/        the database
#   server/       the game server's own tree, because it loads its data files as
#                 modules and they must stay at their original depth (see below)
#   public/       the game's sprites and map, which the admin panel edits
#   config.json   the server's config, written from this environment
#   secrets.env   the database password, generated once
#
# Nothing secret is baked into the image: the repo's own config carries a
# secretKey and bot tokens, so it is deliberately not synced and this script
# writes the config from the container's environment instead.
set -u

DATA=/data/taptap
SRC_SERVER=/app/games/taptap/server
SRC_CLIENT=/app/games/taptap/client
RUN_SERVER="$DATA/server"
LOGS=/data/logs
NODE=/usr/local/node20/bin/node
GAME_PORT="${PA_TAPTAP_API_PORT:-8081}"
UI_PORT="${PA_TAPTAP_PORT:-3001}"

mkdir -p "$DATA" "$LOGS" /run/mysqld
chown mysql:mysql /run/mysqld 2>/dev/null || true

say() { echo "[taptap] $(date -u +%FT%TZ) $*"; }

PID_DB=0
PID_GAME=0
PID_UI=0

stop_all() {
  # Every exit path goes through here. A failed start that left MariaDB running is
  # how this loop grew five databases once: the next cycle could not lock ibdata1
  # and died, which left another one behind.
  for p in "$PID_GAME" "$PID_UI" "$PID_DB"; do
    [ "${p:-0}" -gt 0 ] 2>/dev/null && kill -TERM "$p" 2>/dev/null
  done
  # mysqld is the slow one and needs its signal honoured before the next start.
  for _ in $(seq 1 20); do
    [ "${PID_DB:-0}" -gt 0 ] && kill -0 "$PID_DB" 2>/dev/null || break
    sleep 1
  done
  wait 2>/dev/null
}
trap 'stop_all; exit 0' TERM INT
trap 'stop_all' EXIT

# ---- secrets ---------------------------------------------------------------
if [ ! -f "$DATA/secrets.env" ]; then
  umask 077
  {
    echo "DB_PASS=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
    echo "SECRET_KEY=$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)"
    echo "ADMIN_KEY=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 16)"
  } > "$DATA/secrets.env"
  say "generated $DATA/secrets.env"
fi
# shellcheck disable=SC1090
. "$DATA/secrets.env"

# ---- the database ----------------------------------------------------------
# A previous cycle may have been killed mid-flight. Nothing else in this container
# uses MariaDB, so anything holding this datadir is ours and stale.
pkill -f "mariadbd --user=mysql --datadir=$DATA/mysql" 2>/dev/null && sleep 2

if [ ! -d "$DATA/mysql/mysql" ]; then
  say "initialising the database in $DATA/mysql (first run)"
  mariadb-install-db --user=mysql --datadir="$DATA/mysql" \
    --auth-root-authentication-method=normal >/dev/null 2>&1 \
    || { say "mariadb-install-db failed"; exit 1; }
fi
chown -R mysql:mysql "$DATA/mysql" 2>/dev/null || true

say "starting MariaDB"
mariadbd --user=mysql --datadir="$DATA/mysql" \
  --socket=/run/mysqld/mysqld.sock --pid-file=/run/mysqld/mysqld.pid \
  --bind-address=127.0.0.1 --port=3306 --skip-name-resolve \
  --skip-log-bin --innodb-buffer-pool-size=128M \
  >> "$LOGS/taptap-mysql.log" 2>&1 &
PID_DB=$!

for _ in $(seq 1 60); do
  mariadb-admin --socket=/run/mysqld/mysqld.sock ping >/dev/null 2>&1 && break
  kill -0 "$PID_DB" 2>/dev/null || { say "MariaDB died - see $LOGS/taptap-mysql.log"; exit 1; }
  sleep 1
done
mariadb-admin --socket=/run/mysqld/mysqld.sock ping >/dev/null 2>&1 \
  || { say "MariaDB did not come up"; tail -20 "$LOGS/taptap-mysql.log"; exit 1; }
say "MariaDB ready"

if ! mariadb --socket=/run/mysqld/mysqld.sock -uroot <<SQL
CREATE DATABASE IF NOT EXISTS wtfadventure CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS 'wtfuser'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
CREATE USER IF NOT EXISTS 'wtfuser'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER 'wtfuser'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
ALTER USER 'wtfuser'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON wtfadventure.* TO 'wtfuser'@'127.0.0.1';
GRANT ALL PRIVILEGES ON wtfadventure.* TO 'wtfuser'@'localhost';
FLUSH PRIVILEGES;
SQL
then
  say "could not create the database and user"
  exit 1
fi

# ---- the game's own files --------------------------------------------------
if [ ! -d "$DATA/public" ]; then
  say "seeding $DATA/public from the image"
  cp -a /opt/taptap-public "$DATA/public"
fi

# The server tree lives on the volume, not just its data/ folder.
#
# It has to: the game loads its item, quest and monster definitions as JavaScript
# modules with relative imports (`import x from '../../js/game/...'`), and Node
# resolves through a symlink to the real path - so data/ symlinked to another
# directory depth breaks every one of them with ERR_MODULE_NOT_FOUND. Keeping the
# whole tree together is the only version of this that works, and it means admin
# edits to data/ survive a rebuild. Only node_modules is linked back into the
# image: it is large, and nobody edits it.
if [ ! -d "$RUN_SERVER" ]; then
  say "seeding $RUN_SERVER from the image"
  rsync -a --exclude node_modules --exclude public "$SRC_SERVER"/ "$RUN_SERVER"/
elif ! cmp -s "$SRC_SERVER/package.json" "$RUN_SERVER/package.json"; then
  # The image ships different server code. Refresh it and keep what belongs to
  # this install: data/ (admin edits) and node_modules (linked).
  say "server code in the image changed - refreshing it, keeping data/"
  rsync -a --delete --exclude node_modules --exclude public --exclude data \
    "$SRC_SERVER"/ "$RUN_SERVER"/
fi
rm -rf "$RUN_SERVER/node_modules"
ln -s "$SRC_SERVER/node_modules" "$RUN_SERVER/node_modules"
mkdir -p "$RUN_SERVER/data"

# public/ is static files, so a symlink is fine: nothing imports it as a module.
rm -rf "$RUN_SERVER/public" && ln -s "$DATA/public" "$RUN_SERVER/public"
rm -rf "$SRC_CLIENT/public" && ln -s "$DATA/public" "$SRC_CLIENT/public"

# ---- config ----------------------------------------------------------------
cat > "$DATA/config.json" <<JSON
{
  "name": "Tap-Tap Adventure",
  "host": "127.0.0.1",
  "port": ${GAME_PORT},
  "offlineMode": false,
  "devClient": false,
  "development": false,
  "overrideAuth": false,
  "mysqlHost": "127.0.0.1",
  "mysqlPort": 3306,
  "mysqlUser": "wtfuser",
  "mysqlPassword": "${DB_PASS}",
  "mysqlDatabase": "wtfadventure",
  "debugLevel": "info",
  "localDebug": false,
  "worlds": 1,
  "maxPlayers": 200,
  "gver": 3,
  "updateTime": 200,
  "secretKey": "${SECRET_KEY}",
  "adminKey": "${ADMIN_KEY}",
  "forceCollisions": false,
  "requireEmailVerification": false,
  "llm": {
    "enabled": true,
    "url": "http://host.docker.internal:11434",
    "model": "gemma4:e2b-it-qat"
  }
}
JSON
chmod 600 "$DATA/config.json"
rm -f "$RUN_SERVER/config.json" && ln -s "$DATA/config.json" "$RUN_SERVER/config.json"

# ---- the two applications --------------------------------------------------
say "starting the game server on 127.0.0.1:${GAME_PORT}"
( cd "$RUN_SERVER" && PORT="$GAME_PORT" exec "$NODE" node_modules/.bin/babel-node js/index.js ) \
  >> "$LOGS/taptap-server.log" 2>&1 &
PID_GAME=$!

sleep 2
say "starting the UI on 127.0.0.1:${UI_PORT}"
( cd "$SRC_CLIENT" && exec "$NODE" node_modules/next/dist/bin/next start -p "$UI_PORT" -H 127.0.0.1 ) \
  >> "$LOGS/taptap-ui.log" 2>&1 &
PID_UI=$!

say "up: game pid $PID_GAME, ui pid $PID_UI"

# If either half dies the pair is no longer a game, so stop the lot and let the
# outer loop start it again - a half-running server over a live database is worse
# than a clean restart.
wait -n "$PID_GAME" "$PID_UI"
say "a child exited - restarting everything"
exit 1
