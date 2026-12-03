#!/bin/bash
# Anonymous probe of the PUBLIC surface, from the host, against the Funnel
# hostname. Nothing here is signed in, so every line is what a stranger sees.
# Run this after any deploy that touches auth, Caddy or the gameusers module.
set -u
HOST="${1:-old-host.ts.net}"
B="https://$HOST"

say() { printf '%-58s %s\n' "$1" "$2"; }

# code + size, follow nothing (a redirect is a result, not a thing to chase)
probe() {
  local method="$1" path="$2" want="$3" note="${4:-}"
  local out code size
  out=$(curl -s -o /tmp/probe.body -w '%{http_code} %{size_download}' -X "$method" -m 20 "$B$path" 2>/dev/null)
  code=${out%% *}; size=${out##* }
  if [ "$code" = "$want" ]; then
    say "$method $path" "OK   $code ${size}B $note"
  else
    say "$method $path" "FAIL got $code want $want ${size}B $note"
  fi
}

echo "=== public pages ==="
probe GET /            200 "landing"
probe GET /games/login 200 "player sign-in"
probe GET /games       200 "player hub (anonymous)"
probe GET /login       200 "landing fallback, NOT the dashboard"

echo
echo "=== player API: reachable but not authorised ==="
probe GET /api/modules/gameusers/me     401 "not signed in"
probe GET /api/modules/gameusers/games  401 "catalogue needs a session"
probe GET /api/modules/gameusers/bridge 302 "bridge redirects to sign-in"

echo
echo "=== operator API: not routed at all ==="
for p in /api/modules/gameusers/list /api/modules/gameusers/catalog \
         /api/settings /api/agent/chat /api/jobs /api/modules/gameusers/add; do
  probe GET "$p" 404 "must be invisible"
done

echo
echo "=== game house API: proxied, host-only ==="
probe GET /api/modules/games 403 "no host token"

echo
echo "=== sign-up: open or closed, it must never hand back a session ==="
out=$(curl -s -o /tmp/su.body -w '%{http_code}' -m 20 -X POST \
      -H 'Content-Type: application/json' \
      -d '{"name":"probe-should-not-exist","email":"probe@example.com","password":"0123456789"}' \
      "$B/api/modules/gameusers/signup" 2>/dev/null)
say "POST /api/modules/gameusers/signup" "HTTP $out  body=$(head -c 120 /tmp/su.body)"
if grep -qi 'pa_person\|"person"' /tmp/su.body; then
  echo "  FAIL sign-up returned a session - a new account must stay inert"
else
  echo "  OK   no session for an unconfirmed account"
fi
# 403 = sign-up closed on this server; 200 = open and the account is pending.

echo
echo "=== the published game, on its own origin ==="
G="https://old-host.ts.net:10000"
for p in / /login; do
  printf '%-58s %s\n' "GET $G$p" "$(curl -s -o /dev/null -w '%{http_code}' -m 20 "$G$p")"
done
printf '%-58s %s\n' "POST $G/register (must be 403)" \
  "$(curl -s -o /dev/null -w '%{http_code}' -m 20 -X POST -H 'Content-Type: application/json' -d '{"username":"probe","password":"0123456789"}' "$G/register")"
printf '%-58s %s\n' "GET $G/api/games/trade/admin/overview (not 200)" \
  "$(curl -s -o /dev/null -w '%{http_code}' -m 20 "$G/api/games/trade/admin/overview")"

echo
echo "=== security headers on the player pages ==="
curl -sI -m 20 "$B/games/login" | grep -i -E 'content-security-policy|x-frame-options|referrer-policy|x-robots-tag|x-content-type-options' | sed 's/^/  /'
echo
echo "=== a player page must not leak the dashboard ==="
body=$(curl -s -m 20 "$B/games")
if printf '%s' "$body" | grep -qi -E 'id="app"|/api/settings|PowerAgent|job runner|Tools page'; then
  echo "  WARN /games looks like the dashboard, not the hub"
elif printf '%s' "$body" | grep -qi 'games you can play'; then
  echo "  OK   /games is the player hub"
else
  echo "  WARN /games is neither the hub nor the dashboard - check it"
fi

echo
echo "=== clean the probe rows this script created ==="
docker exec debbiev2 sqlite3 /app/jobs/games.db \
  "DELETE FROM people WHERE email='probe@example.com' OR name LIKE 'probe-%'; DELETE FROM signup_rate;"
docker exec debbiev2 sqlite3 /app/jobs/games.db "SELECT COUNT(*) FROM people;" | sed 's/^/  people left: /'
