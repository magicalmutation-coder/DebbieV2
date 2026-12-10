#!/bin/bash
# Install DebbieV2 on a machine that has Docker. One command, fresh or restored.
#
#   ./install.sh                          # fresh install, asks the important questions
#   ./install.sh --restore ./bundle       # fresh install from a portable bundle
#   ./install.sh --restore state-*.tar.gz # restore the daily data backup (same image)
#   ./install.sh --yes --lan-ip 192.168.1.50 --admin-pass '...'
#
# What it does, in order:
#   1. checks the machine can run it (arch, docker, disk)
#   2. gets the code (clones the repo, or uses --dir if it already has it)
#   3. restores a bundle/backup, or leaves the volume empty
#   4. writes .env (LAN address, engine, generated game secrets)
#   5. builds and starts, waits for the app rather than Caddy
#   6. on a fresh install, creates the first sign-in account and prints it once
#
# It is safe to re-run: an existing volume is never overwritten without asking.
set -euo pipefail

REPO_URL="${PA_REPO_URL:-https://github.com/magicalmutation-coder/DebbieV2.git}"
BRANCH="main"
DIR=""
RESTORE=""
LAN_IP=""
NO_LAN=0
ENGINE="auto"
ADMIN_USER=""
ADMIN_PASS=""
PROJECT="debbiev2"
PORT="7795"
ASSUME_YES=0
BUILD=1

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:-}"; shift 2 ;;
    --repo) REPO_URL="${2:-}"; shift 2 ;;
    --branch) BRANCH="${2:-}"; shift 2 ;;
    --restore) RESTORE="${2:-}"; shift 2 ;;
    --lan-ip) LAN_IP="${2:-}"; shift 2 ;;
    --no-lan) NO_LAN=1; shift ;;
    --engine) ENGINE="${2:-}"; shift 2 ;;
    --admin-user) ADMIN_USER="${2:-}"; shift 2 ;;
    --admin-pass) ADMIN_PASS="${2:-}"; shift 2 ;;
    --project) PROJECT="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    --no-build) BUILD=0; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --help|-h) usage ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

# Every compose call names the project explicitly: compose otherwise takes it from
# the directory name, so a checkout in ~/DebbieV2 would silently call its volume
# debbiev2_debbiev2-state while the docs (and the volume check below) say
# $PROJECT_debbiev2-state, and `docker compose -p test2 down -v` would find nothing.
compose() { docker compose -p "$PROJECT" "$@"; }

ask() { # ask "question" "default" -> sets REPLY
  local q="$1" d="${2:-}"
  if [ "$ASSUME_YES" = "1" ]; then REPLY="$d"; return; fi
  if [ -n "$d" ]; then printf '%s [%s]: ' "$q" "$d"; else printf '%s: ' "$q"; fi
  read -r REPLY
  [ -n "$REPLY" ] || REPLY="$d"
}

say() { printf '  %s\n' "$1"; }
step() { printf '\n== %s\n' "$1"; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# /dev/urandom -> alphanumerics. Both xxd and base64 are missing on some NAS
# firmwares (QNAP ships base64 but not xxd), and an empty secret is worse than
# one that is merely shorter than the comment says.
#
# '|| true' is load-bearing: head closes the pipe when it has its bytes, tr dies of
# SIGPIPE (141), and under this script's 'set -o pipefail' that status propagates
# into whatever it is assigned to - which is how the first successful install
# stopped without a word at "the first sign-in account".
rand_alnum() { tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- 1. preflight
step "checking this machine"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) say "arch   $ARCH (amd64 image is fine)" ;;
  aarch64|arm64) echo "  this is $ARCH and the image is amd64 - not supported yet" >&2; exit 1 ;;
  *) say "arch   $ARCH (unverified)" ;;
esac

# QNAP (and some other NAS firmware) install docker under a package directory
# instead of PATH, so a perfectly healthy daemon looks like "docker is not
# installed". Adopt Container Station's CLI if it is there.
if ! command -v docker >/dev/null 2>&1; then
  for pkgbin in /share/*/.qpkg/container-station/bin; do
    if [ -x "$pkgbin/docker" ]; then
      PATH="$pkgbin:$PATH"; export PATH
      say "docker $pkgbin/docker (Container Station, not on PATH)"
      break
    fi
  done
fi
if ! command -v docker >/dev/null 2>&1; then
  echo "  docker is not installed. Install Docker first, then run this again." >&2
  exit 1
fi
if ! docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then
  echo "  docker is installed but the daemon is not answering." >&2
  exit 1
fi
say "docker $(docker version --format '{{.Server.Version}}')"

AVAIL_GB=$(df -Pk . | awk 'NR==2 {print int($4/1024/1024)}')
say "disk   ${AVAIL_GB} GB free here"
if [ "$AVAIL_GB" -lt 15 ]; then
  echo "  under 15 GB free - a restore needs about 10 GB and a fresh build about 8 GB." >&2
  ask "Continue anyway? (y/N)" "n"
  [ "$(lower "$REPLY")" = "y" ] || exit 1
fi

# ------------------------------------------------------------------- 2. the code
step "the code"
if [ -z "$DIR" ]; then
  if [ -f "$PWD/docker-compose.yml" ] && [ -f "$PWD/install.sh" ]; then
    DIR="$PWD"
  else
    ask "Where should it live?" "$HOME/debbiev2"
    DIR="$REPLY"
  fi
fi
if [ -d "$DIR/.git" ]; then
  say "repo   $DIR (updating)"
  git -C "$DIR" fetch --quiet origin "$BRANCH" && git -C "$DIR" checkout --quiet "$BRANCH" \
    && git -C "$DIR" pull --ff-only --quiet origin "$BRANCH" || say "could not update - using what is here"
elif [ -f "$DIR/docker-compose.yml" ]; then
  say "repo   $DIR (no git, using as-is)"
else
  say "clone  $REPO_URL -> $DIR"
  git clone --quiet --branch "$BRANCH" "$REPO_URL" "$DIR"
fi
cd "$DIR"

# ----------------------------------------------------- 3. restore or empty volume
VOL="${PROJECT}_debbiev2-state"
step "data"
RESTORE_KIND=""
if [ -n "$RESTORE" ]; then
  if [ -d "$RESTORE" ] && [ -f "$RESTORE/state.tar.gz" ]; then
    RESTORE_KIND="bundle"; say "bundle  $RESTORE"
  elif [ -f "$RESTORE" ]; then
    RESTORE_KIND="backup"; say "backup  $RESTORE"
  else
    echo "  --restore wants a bundle directory (image.tar + state.tar.gz) or a state-*.tar.gz" >&2
    exit 1
  fi
elif docker volume ls -q 2>/dev/null | grep -qx "$VOL"; then
  say "a volume called $VOL already exists"
  ask "Keep its data? (Y/n)" "y"
  if [ "$(lower "$REPLY")" = "n" ]; then
    ask "Type DELETE to wipe $VOL" ""
    [ "$REPLY" = "DELETE" ] || { echo "  not wiped - stopping"; exit 1; }
    docker volume rm "$VOL" >/dev/null
    say "wiped"
  else
    say "keeping the existing data"
  fi
fi

# --------------------------------------------------------------- 4. settings
step "settings"
if [ -f .env ]; then
  say ".env    keeping the one here"
elif [ "$RESTORE_KIND" = "bundle" ] && [ -f "$RESTORE/env.original" ]; then
  cp "$RESTORE/env.original" .env
  say ".env    from the bundle (secrets included)"
else
  : > .env
  say ".env    new"
fi

if [ "$NO_LAN" = "1" ]; then
  LAN_IP="127.0.0.1"
elif [ -z "$LAN_IP" ]; then
  detected=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')
  say "lan     ${detected:-none found}"
  if [ -n "$detected" ]; then
    ask "Bind :80/:443/:3100 to this address?" "$detected"
    LAN_IP="$REPLY"
  else
    LAN_IP="127.0.0.1"
  fi
fi

put() { # put KEY VALUE - replace or append, never duplicate
  local k="$1" v="$2"
  if grep -q "^${k}=" .env 2>/dev/null; then
    sed -i "s|^${k}=.*|${k}=${v}|" .env
  else
    printf '%s=%s\n' "$k" "$v" >> .env
  fi
}

put PA_LAN_IP "$LAN_IP"

# Engine: reuse a host Ollama if there is one, else the bundled engine. A new box
# with no host engine and a .env pointing at one is a working dashboard with a
# dead agent - the most common way a fresh install "half works".
host_ok=0
if curl -fsS --max-time 3 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then host_ok=1; fi
case "$ENGINE" in
  host) put PA_OLLAMA_IN_CONTAINER 0; put PA_OLLAMA_HOST http://host.docker.internal:11434
        say "engine  host Ollama" ;;
  local) put PA_OLLAMA_IN_CONTAINER 1; put PA_OLLAMA_HOST http://127.0.0.1:11434
         say "engine  bundled engine" ;;
  *) if [ "$host_ok" = "1" ]; then
       put PA_OLLAMA_IN_CONTAINER 0; put PA_OLLAMA_HOST http://host.docker.internal:11434
       say "engine  host Ollama (found on this machine)"
     else
       put PA_OLLAMA_IN_CONTAINER 1; put PA_OLLAMA_HOST http://127.0.0.1:11434
       say "engine  bundled engine (no host Ollama found)"
     fi ;;
esac

# Secrets the compose file needs; generated once, kept on re-runs.
if ! grep -q '^STARLANES_ADMIN_PASS=' .env || [ -z "$(sed -n 's/^STARLANES_ADMIN_PASS=//p' .env)" ]; then
  put STARLANES_ADMIN_PASS "$(rand_alnum 20)"
fi
if ! grep -q '^PA_STARLANES_AGENT_TOKEN=' .env || [ -z "$(sed -n 's/^PA_STARLANES_AGENT_TOKEN=//p' .env)" ]; then
  put PA_STARLANES_AGENT_TOKEN "$(rand_alnum 48)"
fi
put STARLANES_ADMIN_USER owner
put STARLANES_ADMIN_SYNC 0
[ -n "$(sed -n 's/^OLLAMA_CONTEXT_LENGTH=//p' .env)" ] || put OLLAMA_CONTEXT_LENGTH 16384

# The two bundled games live in their own private repositories and are copied into
# this directory by scripts/sync-starlanes.sh / sync-taptap.sh. A clone without them
# used to fail the whole build on a missing COPY; now it builds the app without the
# games, which the entrypoint already skips.
if [ -f games/starlanes/package.json ] && [ -f games/taptap/package.json ]; then
  put PA_BUILD_TARGET games
else
  put PA_BUILD_TARGET nogames
  say "games   not in this checkout - building without StarLanes and Tap-Tap"
fi

# A non-default project or port needs an override: container_name and the mapped
# ports are fixed in the compose file, so two installs on one host would collide.
if [ "$PROJECT" != "debbiev2" ] || [ "$PORT" != "7795" ]; then
  cat > docker-compose.override.yml <<EOF
# Generated by install.sh for project '$PROJECT' on port $PORT.
# !override REPLACES the port list: compose appends by default, and a second
# install would otherwise still publish 7795/8443/6080 and collide with the first.
services:
  debbiev2:
    container_name: ${PROJECT}
    ports: !override
      - "${PORT}:7795"
EOF
  say "override project $PROJECT, dashboard on :$PORT (no LAN/game ports)"
fi

# ------------------------------------------------------------------ 5. restore
if [ "$RESTORE_KIND" = "bundle" ]; then
  step "restoring the bundle"
  docker load -i "$RESTORE/image.tar" | tail -1 | sed 's/^/  /'
fi

step "building and starting"
if [ "$BUILD" = "1" ] && [ "$RESTORE_KIND" != "bundle" ]; then
  compose build 2>&1 | tail -1 | sed 's/^/  /'
fi
compose up -d 2>&1 | tail -2 | sed 's/^/  /'

if [ "$RESTORE_KIND" = "bundle" ] || [ "$RESTORE_KIND" = "backup" ]; then
  # Extract only after the volume exists, and only while nothing is writing.
  compose stop >/dev/null 2>&1 || true
  if [ "$RESTORE_KIND" = "bundle" ]; then SRC="$RESTORE/state.tar.gz"; else SRC="$RESTORE"; fi
  say "extracting $(basename "$SRC")"
  # tar exits 2 when it cannot apply a mode to a symlink - overlay2 on this NAS
  # answers "Bad address" for exactly four of them - after writing every file.
  # So the exit code is not a verdict: compare the volume against the archive,
  # which is what "did the restore work" actually means.
  tar_rc=0
  compose run -T --rm --entrypoint sh debbiev2 \
    -c 'tar xzf - -C /data --no-same-permissions --warning=no-timestamp' < "$SRC" || tar_rc=$?
  if [ "$tar_rc" -ne 0 ]; then
    want=$(tar tzf "$SRC" 2>/dev/null | wc -l | tr -dc '0-9')
    got=$(compose run -T --rm --entrypoint sh debbiev2 -c 'find /data -mindepth 1 | wc -l' 2>/dev/null | tr -dc '0-9')
    want=${want:-0}; got=${got:-0}
    if [ "$got" -lt "$want" ]; then
      echo "  the restore looks incomplete ($got of $want entries) - stopping" >&2
      exit 1
    fi
    say "tar exited $tar_rc; the volume holds $got of $want entries, carrying on"
  fi
  compose up -d >/dev/null 2>&1
fi

# ------------------------------------------------------------------- 6. wait
step "waiting for the app (Caddy answers first, so not that)"
CODE=000
for _ in $(seq 1 90); do
  CODE=$(docker exec "$PROJECT" curl -s -o /dev/null -w '%{http_code}' --max-time 4 \
         http://127.0.0.1:7795/api/auth/state 2>/dev/null || true)
  case "$CODE" in 200|401) break ;; esac
  sleep 2
done
if [ "$CODE" != "200" ] && [ "$CODE" != "401" ]; then
  echo "  the app did not answer. Logs:" >&2
  docker logs "$PROJECT" --tail 25 >&2
  exit 1
fi
say "app     up"

# ------------------------------------------------------- 7. the first account
if [ "$RESTORE_KIND" = "" ]; then
  step "the first sign-in account"
  # A fresh volume has an empty users.json - there is no signup page, so an
  # install without this step cannot be logged into at all.
  #
  # Ask the auth module for the count. The old check was a grep for "word space"
  # over the -List table, which also matches its own header row AND the friendly
  # "No users yet. Create one with: ..." line - so every fresh install decided an
  # account existed, created none, and served a dashboard nobody could sign in to.
  #
  # -File, not -Command: reading the snippet from stdin through -Command makes the
  # console host emit "[?1h" escapes, whose digits survive a tr and turn 0 users
  # into eleven million.
  existing=$(docker exec -i "$PROJECT" sh -c 'cat > /tmp/pa-count.ps1; exec pwsh -NoProfile -File /tmp/pa-count.ps1' <<'PS' 2>/dev/null | tr -dc '0-9'
. /app/core/88-auth-users.ps1
$S = [pscustomobject]@{ Agent = [pscustomobject]@{ Root = '/data' } }
'COUNT=' + @((Read-AuthStore $S).users).Count
PS
)
  existing=${existing:-0}
  if [ "$existing" -gt 0 ]; then
    say "an account already exists - leaving it alone"
  else
    if [ -z "$ADMIN_USER" ]; then ask "Sign-in user name" "owner"; ADMIN_USER="$REPLY"; fi
    if [ -z "$ADMIN_PASS" ]; then
      if [ "$ASSUME_YES" = "1" ]; then
        ADMIN_PASS="$(rand_alnum 14)"
      else
        ask "Password (blank = generate one)" ""
        ADMIN_PASS="$REPLY"
        if [ -z "$ADMIN_PASS" ]; then
          ADMIN_PASS="$(rand_alnum 14)"
        fi
      fi
    fi
    docker exec "$PROJECT" pwsh -NoProfile -File /app/reset-password.ps1 \
      -User "$ADMIN_USER" -Password "$ADMIN_PASS" >/dev/null
    say "account $ADMIN_USER created"
    echo
    echo "  ┌──────────────────────────────────────────────┐"
    printf '  │  user: %-38s │\n' "$ADMIN_USER"
    printf '  │  pass: %-38s │\n' "$ADMIN_PASS"
    echo "  └──────────────────────────────────────────────┘"
    echo "  Written once, not stored anywhere else. Change it in Settings > Security,"
    echo "  and add an authenticator there if remote sign-in is on."
  fi
fi

# ------------------------------------------------------------------- 8. done
step "done"
if [ "$NO_LAN" = "1" ]; then
  echo "  http://127.0.0.1:$PORT"
else
  echo "  http://$LAN_IP:$PORT"
  [ "$PORT" = "3100" ] || echo "  http://$LAN_IP:3100   (the game, if StarLanes is installed)"
fi
echo
echo "  logs:      docker logs -f $PROJECT"
echo "  restart:   docker compose restart"
echo "  backup:    sudo bash scripts/backup-data.sh   (or install the timer, docs/DEPLOY.md)"
echo "  copy away: the Copy app in Config, or scripts/export-portable.sh"
