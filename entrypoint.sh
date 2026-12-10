#!/bin/bash
# Single-container startup: prepare persistent state, start Ollama and the
# bundled Copilot bridge, apply env settings, then hand off to PowerAgent.
set -e

: "${PA_UI_PORT:=7795}"
: "${PA_BIND_ADDRESS:=0.0.0.0}"
: "${PA_COPILOT_PORT:=8100}"
: "${PA_OLLAMA_IN_CONTAINER:=1}"

# PowerShell code uses $env:TEMP throughout; Linux containers only set TMPDIR.
: "${TMPDIR:=/tmp}"
export TMPDIR TEMP="$TMPDIR" TMP="$TMPDIR"

mkdir -p /data/{jobs,data,workspace,media,logs,ollama/models,copilot-session,trash}

# Copilot sign-in needs a visible browser. The display is normally off; the
# Settings > Copilot "connect" button starts it (vnc-up.sh) and a watcher takes
# it down when the sign-in finishes. PA_VNC=1 starts it at boot for debugging.
if [ "${PA_VNC:-0}" = "1" ]; then
  /usr/local/bin/vnc-up.sh
  export DISPLAY=:99
  echo "Sign-in display: http://<host>:6080/vnc.html"
fi

# Seed the volume's data dir from the image: data/ ships content (the shades
# atlas, matrix/menus) that the symlink would otherwise hide. No-clobber, so the
# operator's own files always win and this is safe on every boot.
if [ -d /app/data ]; then
  cp -an /app/data/. /data/data/ 2>/dev/null || true
fi

# Point the app's mutable directories at the one persistent volume.
for d in jobs data workspace media; do
  rm -rf "/app/$d"
  ln -s "/data/$d" "/app/$d"
done

# Directories the operator or the agent writes into. Seeded from the image on
# first run, then the volume wins so a rebuild never loses them.
for d in notes daybook inbox skills; do
  mkdir -p "/data/$d"
  if [ -d "/app/$d" ] && [ -z "$(ls -A "/data/$d" 2>/dev/null)" ]; then
    cp -a "/app/$d/." "/data/$d/" 2>/dev/null || true
  fi
  rm -rf "/app/$d"
  ln -s "/data/$d" "/app/$d"
done

# Installed avatar packs land in assets/avatars.
mkdir -p /data/assets/avatars
if [ -d /app/assets/avatars ]; then
  if [ -z "$(ls -A /data/assets/avatars 2>/dev/null)" ]; then
    cp -a /app/assets/avatars/. /data/assets/avatars/ 2>/dev/null || true
  fi
  rm -rf /app/assets/avatars
  ln -s /data/assets/avatars /app/assets/avatars
fi

# ---- Feature apps live on the volume ------------------------------------
# The App Store has to be the authority: an app the operator removed must not
# come back with the next rebuild, and an app installed from the store must not
# vanish when the image is replaced. So modules/ is a symlink to the volume.
#
# scripts/modules-sync.py does the seeding and the upgrade: a module the volume
# lacks is copied in (unless the operator removed it), and a module whose image
# version is newer is replaced - without that, fixing a built-in app in a new
# image would never reach an existing install, because the volume copy is what
# runs.
export PA_APPS_REMOVED=/data/apps-removed.txt
touch "$PA_APPS_REMOVED"
# Seed from the stable copy when the image has one: /app/modules is a symlink on
# every boot after the first, so comparing against it would compare the volume
# with itself and never upgrade anything.
SEED_DIR=/app/modules
if [ -d /opt/modules-seed ]; then SEED_DIR=/opt/modules-seed; fi
mkdir -p /data/modules
python3 /usr/local/bin/modules-sync.py "$SEED_DIR" /data/modules "$PA_APPS_REMOVED" \
  || echo "[modules] sync failed - keeping the volume copy"
if [ -d /app/modules ] && [ ! -L /app/modules ]; then
  rm -rf /app/modules
  ln -s /data/modules /app/modules
fi

# Module-private state (modules/<name>/data).
for md in /app/modules/*/data; do
  [ -d "$md" ] || continue
  name="$(basename "$(dirname "$md")")"
  mkdir -p "/data/modules/$name/data"
  if [ -z "$(ls -A "/data/modules/$name/data" 2>/dev/null)" ]; then
    cp -a "$md/." "/data/modules/$name/data/" 2>/dev/null || true
  fi
  rm -rf "$md"
  ln -s "/data/modules/$name/data" "$md"
done

# WhatsApp link (the session is the QR pairing).
if [ -d /app/bridges/whatsapp/session ]; then
  mkdir -p /data/whatsapp-session
  if [ -z "$(ls -A /data/whatsapp-session 2>/dev/null)" ]; then
    cp -a /app/bridges/whatsapp/session/. /data/whatsapp-session/ 2>/dev/null || true
  fi
  rm -rf /app/bridges/whatsapp/session
  ln -s /data/whatsapp-session /app/bridges/whatsapp/session
fi

# Root-level state files (accounts, schedules, links, ...) must survive a
# rebuild too, or the sign-in account is recreated empty every deploy.
for f in users.json schedules.json routines-state.json watches.json triggers.json \
         crew.json links.json store.json mcp.json voice-agents.json \
         evals.json eval-results.json creds.env .env; do
  [ -e "/app/$f" ] || [ -e "/data/$f" ] || continue
  [ -e "/data/$f" ] || cp "/app/$f" "/data/$f"
  rm -f "/app/$f"
  ln -s "/data/$f" "/app/$f"
done

# ---- The App Store: a remote, not an image artefact -----------------------
# app/data/store is gitignored, so whatever is baked into the image is simply
# whatever the build host happened to have checked out - it is not a pinned
# snapshot and nothing verifies it. Seeding a fresh volume from it means a
# brand-new install can start with an ancient or arbitrary catalogue.
#
# So when the volume has no git clone of the remote store, fetch it. The baked
# copy stays as the offline fallback. A real clone has .git, so this runs once:
# after a successful clone every later boot skips it, and a failed clone leaves
# no .git and is retried on the next boot.
if [ ! -d /data/data/store/pas/.git ]; then
  store_url=""
  store_branch="main"
  for cfg in /data/store.json /app/store.json; do
    [ -f "$cfg" ] || continue
    read -r store_url store_branch < <(python3 - "$cfg" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit
s = next((x for x in d.get("stores", []) if x.get("name") == "pas"), {})
print((s.get("url") or "").strip(), (s.get("branch") or "main").strip() or "main")
PY
)
    [ -n "$store_url" ] && break
  done
  if [ -n "$store_url" ] && command -v git >/dev/null 2>&1; then
    tmp="/data/data/store/.pas-clone-$$"
    rm -rf "$tmp"
    if git clone --quiet --branch "$store_branch" "$store_url" "$tmp" 2>/dev/null; then
      rm -rf /data/data/store/pas
      mv "$tmp" /data/data/store/pas
      echo "[store] cloned $store_url ($store_branch)"
    else
      rm -rf "$tmp"
      echo "[store] clone of $store_url failed - keeping the copy baked into the image (may be out of date)"
    fi
  else
    echo "[store] no store remote configured - keeping the copy baked into the image (may be out of date)"
  fi
fi

# ---- Ollama ---------------------------------------------------------------
if [ "$PA_OLLAMA_IN_CONTAINER" = "1" ]; then
  export OLLAMA_MODELS="${OLLAMA_MODELS:-/data/ollama/models}"
  mkdir -p "$OLLAMA_MODELS"
  echo "Starting bundled Ollama (models: $OLLAMA_MODELS) ..."
  # OLLAMA_HOST is Ollama's bind address; the app's address is PA_OLLAMA_HOST.
  # 4k is Ollama's default and far too small for PowerAgent's tool prompt;
  # 16k keeps the CPU usable while giving the agent room to see its tools.
  OLLAMA_HOST=127.0.0.1:11434 \
  OLLAMA_CONTEXT_LENGTH="${OLLAMA_CONTEXT_LENGTH:-16384}" \
    ollama serve > /data/logs/ollama.log 2>&1 &
  ollama_pid=$!
  for i in $(seq 1 60); do
    if curl -fsS http://127.0.0.1:11434/api/version >/dev/null 2>&1; then
      echo "Ollama ready: $(curl -fsS http://127.0.0.1:11434/api/version)"
      break
    fi
    if ! kill -0 "$ollama_pid" 2>/dev/null; then
      echo "Ollama exited. Log:" >&2
      cat /data/logs/ollama.log >&2
      exit 1
    fi
    sleep 1
  done
  PA_OLLAMA_HOST="${PA_OLLAMA_HOST:-http://127.0.0.1:11434}"
  # Where PowerAgent's monitor should read Ollama's traffic from. The bundled
  # engine logs to /data/logs/ollama.log; without this the dashboard looks in
  # ~/ollama/server.log and reports the log MISSING.
  export OLLAMA_LOG="${OLLAMA_LOG:-/data/logs/ollama.log}"

  # Optional first-boot model pulls, in the background so startup is not blocked.
  if [ -n "${PA_OLLAMA_PULL:-}" ]; then
    (
      IFS=','
      for model in $PA_OLLAMA_PULL; do
        model="$(echo "$model" | xargs)"
        [ -z "$model" ] && continue
        echo "pulling $model ..."
        ollama pull "$model" || echo "pull failed: $model" >&2
      done
    ) >> /data/logs/ollama-pull.log 2>&1 &
  fi
else
  if [ -z "${PA_OLLAMA_HOST:-}" ]; then
    echo "PA_OLLAMA_IN_CONTAINER=0 requires PA_OLLAMA_HOST" >&2
    exit 1
  fi
  echo "Using external Ollama at $PA_OLLAMA_HOST"
fi
: "${PA_OLLAMA_HOST:=http://127.0.0.1:11434}"
export PA_OLLAMA_HOST

# ---- Piper voice ----------------------------------------------------------
# One voice is 60-110 MB, so it is fetched once into the persistent media dir
# rather than baked into the image. Backgrounded so startup is not blocked.
mkdir -p /data/media/piper-voices
if ! ls /data/media/piper-voices/*.onnx > /dev/null 2>&1; then
  (
    base="https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_GB/alan/medium"
    curl -fsSL -o /data/media/piper-voices/en_GB-alan-medium.onnx "$base/en_GB-alan-medium.onnx" &&
    curl -fsSL -o /data/media/piper-voices/en_GB-alan-medium.onnx.json "$base/en_GB-alan-medium.onnx.json" &&
    echo "voice downloaded"
  ) >> /data/logs/piper-voice.log 2>&1 &
fi

# ---- Settings -------------------------------------------------------------
if [ ! -f /data/ollamamon.settings.json ]; then
  cp /app/ollamamon.settings.json /data/ollamamon.settings.json
fi
rm -f /app/ollamamon.settings.json
ln -s /data/ollamamon.settings.json /app/ollamamon.settings.json
python3 /usr/local/bin/apply-env.py /data/ollamamon.settings.json

# ---- Copilot bridge -------------------------------------------------------
# A crashed Chromium leaves a singleton lock in the profile; the next launch then
# refuses to start ("profile appears to be in use"). Clear it on every boot,
# when no browser from this container can still be running.
rm -f /data/copilot-session/profile/SingletonLock \
      /data/copilot-session/profile/SingletonCookie \
      /data/copilot-session/profile/SingletonSocket

# The bridge that ships with the app is the current one (refresh token over
# plain HTTP, no browser for renewal). One session directory, shared by it and
# by the dashboard's sign-in button.
rm -rf /app/bridges/copilot/session
ln -s /data/copilot-session /app/bridges/copilot/session
(
  cd /app/bridges/copilot
  HOST=127.0.0.1 PORT="$PA_COPILOT_PORT" COPILOT_TUI=0 \
    python3 app.py > /data/logs/copilot-bridge.log 2>&1
) &
bridge_pid=$!

echo "Waiting for Copilot bridge on 127.0.0.1:${PA_COPILOT_PORT} ..."
for i in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:${PA_COPILOT_PORT}/v1/models" >/dev/null 2>&1; then
    echo "Copilot bridge ready."
    break
  fi
  if ! kill -0 "$bridge_pid" 2>/dev/null; then
    echo "Copilot bridge exited. Log:" >&2
    cat /data/logs/copilot-bridge.log >&2
    exit 1
  fi
  sleep 1
done

# ---- WhatsApp bridge ------------------------------------------------------
# Started independently of the dashboard: a linked device must keep receiving
# with no page open. Only when the operator has WhatsApp enabled in settings.
if python3 -c "import json,sys;d=json.load(open('/data/ollamamon.settings.json'));sys.exit(0 if d.get('whatsapp') else 1)" 2>/dev/null; then
  pwsh -NoProfile -File /app/start-whatsapp.ps1 -Quiet \
    >> /data/logs/whatsapp-autostart.log 2>&1 &
fi

# ---- StarLanes (bundled game) ---------------------------------------------
# The game runs as a child process here, not as a second container: one image,
# one volume, one thing to move. Its own Node 20 runtime is used because the
# native better-sqlite3 binding is built for that ABI. A restart loop is the
# whole supervision story - if the game dies the agent must not.
#   PA_STARLANES=0 switches it off entirely.
if [ "${PA_STARLANES:-1}" = "1" ] && [ -f /app/games/starlanes/server.js ]; then
  mkdir -p /data/starlanes
  export STARLANES_DB="${STARLANES_DB:-/data/starlanes/starlanes.db}"
  export STARLANES_PORT="${STARLANES_PORT:-3100}"
  export STARLANES_PROVIDER="${STARLANES_PROVIDER:-ollama}"
  export STARLANES_LLM_URL="${STARLANES_LLM_URL:-http://host.docker.internal:11434}"
  export STARLANES_MODEL="${STARLANES_MODEL:-gemma4:e2b-it-qat}"
  # The dashboard's secret has a PA_ prefix (it belongs to the dashboard); the
  # game's internal endpoint reads the unprefixed name.
  export STARLANES_AGENT_TOKEN="${STARLANES_AGENT_TOKEN:-${PA_STARLANES_AGENT_TOKEN:-}}"
  (
    # set +e: the loop MUST survive the game exiting. The entrypoint runs with
    # set -e, and without this the first non-zero exit (a crash, or the app's
    # removeFunction stopping the game) kills the supervisor itself - after which
    # a reinstall silently has nothing to start it.
    set +e
    while true; do
      # The game belongs to the app: if the app is not installed, the server
      # stays down. Removing the app therefore stops the game within a few
      # seconds, and installing it again brings it back without a restart.
      # The operator can pause the games from the Game House ("pause games"): one
      # marker file stops the supervisor starting them again, and removing it brings
      # them back within one loop. Killing the process alone was not enough - the
      # supervisor would restart it five seconds later.
      if [ -d /app/modules/starlanes ] && [ ! -f /data/games-off ]; then
        # The app's removeFunction deletes /data/starlanes, so a reinstall has to
        # recreate the folder before the game opens its database - better-sqlite3
        # will not create a missing directory.
        mkdir -p /data/starlanes
        echo "[starlanes] starting $(date -u +%FT%TZ) on port $STARLANES_PORT"
        PORT="$STARLANES_PORT" /usr/local/node20/bin/node /app/games/starlanes/server.js
        echo "[starlanes] exited ($?) - restarting in 5s"
      fi
      sleep 5
    done
  ) >> /data/logs/starlanes.log 2>&1 &
  echo "StarLanes: bundled, port $STARLANES_PORT (log: /data/logs/starlanes.log)"
fi

# ---- Tap-Tap (bundled game, with its database) -----------------------------
# Three processes, one container: MariaDB, the game server and the Next UI, all
# started by scripts/taptap-start.sh. This is the point of bundling it - the game
# was three services (wtf-mysql, wtf-server, wtf-client) and one image is one
# thing to move.
#
# The database is inside this container rather than a second one because Tap-Tap
# was written against MySQL and its data layer is 33 KB of hand-written SQL:
# running the engine here is a packaging decision, porting the queries would be a
# rewrite of a working game. PA_TAPTAP=0 switches it off entirely.
if [ "${PA_TAPTAP:-1}" = "1" ] && [ -f /app/games/taptap/client/package.json ]; then
  (
    set +e
    while true; do
      # The game belongs to the app, exactly like StarLanes: if the app is not
      # installed the processes stay down, and installing it brings it back.
      if [ -d /app/modules/taptap ] && [ ! -f /data/games-off ]; then
        /usr/local/bin/taptap-start.sh
        echo "[taptap] exited ($?) - restarting in 10s"
      fi
      sleep 10
    done
  ) >> /data/logs/taptap.log 2>&1 &
  echo "Tap-Tap: bundled (ui ${PA_TAPTAP_PORT:-3001}, game ${PA_TAPTAP_API_PORT:-8081}, MariaDB local)"
fi

# ---- HTTPS (optional) -----------------------------------------------------
# Names served by this container must resolve to the box, inside the container.
# Do not rely on the router here: systemd-resolved on the host answers a name
# that the public zone publishes as a CNAME (lanes -> nas-02...), and the
# router's own entry for that CNAME points at another machine. Windows takes the
# A record and works; every Linux resolver follows the alias and lands elsewhere.
# So each host in the site list gets a hosts entry pointing at the LAN address
# this container is published on - which is the one the browser uses too.
if [ -n "${PA_LAN_IP:-}" ] && [ -f /data/caddy/sites.json ]; then
  python3 - "$PA_LAN_IP" <<'PY' || true
import json, sys
ip = sys.argv[1]
try:
    sites = json.load(open("/data/caddy/sites.json", encoding="utf-8"))
except Exception:
    sites = []
lines = []
for s in sites if isinstance(sites, list) else []:
    host = str(s.get("host") or "").strip().lower()
    if host and host not in ("localhost",):
        lines.append(ip + "\t" + host)
if lines:
    try:
        with open("/etc/hosts", "a", encoding="utf-8") as f:
            f.write("\n# named sites served by this container\n")
            f.write("\n".join(lines) + "\n")
        print("[hosts] " + ", ".join(lines).replace(ip, ip + " ->"))
    except Exception as exc:
        print("[hosts] could not write /etc/hosts: %s" % exc)
PY
fi

if [ -n "${PA_TLS_DOMAIN:-}" ]; then
  # Caddy fronts the dashboard when PA_TLS_DOMAIN is set AND a certificate is in
  # /data/caddy; the named LAN sites need only the generated Caddyfile. Without a
  # domain, HTTP on PA_UI_PORT is still served and nothing changes.
  # Landing page for guests: seeded once, then owned by the operator.
  mkdir -p /data/public
  if [ ! -f /data/public/index.html ]; then
    cp /opt/public/index.html /data/public/index.html 2>/dev/null || true
  fi
  # One front door: generated from the environment and the editable site
  # list (/data/caddy/sites.json). Settings > Caddy edits that list and
  # reloads; nothing about a host name is baked into this script.
  python3 /usr/local/bin/caddy-config.py || echo "caddy-config failed; keeping the previous Caddyfile"

  caddy run --config /data/caddy/Caddyfile --adapter caddyfile \
    > /data/logs/caddy.log 2>&1 &
  echo "Public games (Funnel): https://${PA_TLS_DOMAIN}"
fi

# ---- PowerAgent -----------------------------------------------------------
args=(-NoProfile -File /app/poweragent.ps1
      -Port "$PA_UI_PORT"
      -BindAddress "$PA_BIND_ADDRESS"
      -Ollama "$PA_OLLAMA_HOST")
if [ -n "${PA_AUTH_TOKEN:-}" ]; then
  args+=(-Auth -Token "$PA_AUTH_TOKEN")
fi

echo "Starting PowerAgent: pwsh ${args[*]}"
exec pwsh "${args[@]}"
