#!/bin/bash
# Run this ON the machine you want to move to, before copying 8 GB to it.
#
#   bash preflight-target.sh [bundle-dir]
#
# It answers the four questions that decide whether the bundle will run there:
# architecture, Docker, disk, and the ports the compose file binds. A failure here
# is cheap; the same failure after the copy costs a quarter of an hour.
set -uo pipefail

BUNDLE="${1:-.}"
fail=0
say() { printf '  %-46s %s\n' "$1" "$2"; }
bad() { say "$1" "$2"; fail=1; }

echo "=== architecture ==="
arch="$(uname -m)"
case "$arch" in
  x86_64|amd64) say "cpu" "$arch - matches the image (linux/amd64)" ;;
  aarch64|arm64) bad "cpu" "$arch - the image is amd64; it needs a rebuild for this machine" ;;
  *) say "cpu" "$arch - check the image architecture before copying" ;;
esac

echo
echo "=== docker ==="
if ! command -v docker >/dev/null 2>&1; then
  bad "docker" "not installed"
else
  if docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then
    say "docker" "server $(docker version --format '{{.Server.Version}}') ($(docker version --format '{{.Server.Os}}/{{.Server.Arch}}'))"
  else
    bad "docker" "installed but no daemon answering - start it (Container Station / dockerd)"
  fi
fi

echo
echo "=== disk ==="
need=$((20 * 1024 * 1024))
avail=$(df -Pk "${BUNDLE}" 2>/dev/null | awk 'NR==2 {print $4}')
if [ -n "${avail:-}" ]; then
  say "free where the bundle goes" "$((avail / 1024 / 1024)) GB"
  [ "$avail" -lt "$need" ] && bad "space" "need about 20 GB (8 GB bundle, 7 GB volume, plus the image)"
else
  say "free where the bundle goes" "could not tell"
fi
davail=$(df -Pk /var/lib/docker 2>/dev/null | awk 'NR==2 {print $4}')
[ -n "${davail:-}" ] && say "free under /var/lib/docker" "$((davail / 1024 / 1024)) GB"

echo
echo "=== memory ==="
say "ram" "$(awk '/MemTotal/ {printf "%d GB", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo unknown)"
echo "  (the stack wants ~2 GB; a local model on CPU makes it slower, not bigger)"

echo
echo "=== ports the compose file binds ==="
busy=0
for p in 80 443 3100 7795 8443 6080 13100; do
  if (command -v ss >/dev/null && ss -ltn 2>/dev/null | grep -q ":$p ") \
     || (command -v netstat >/dev/null && netstat -ltn 2>/dev/null | grep -q ":$p "); then
    say "port $p" "IN USE"
    busy=1
  else
    say "port $p" "free"
  fi
done
[ "$busy" = "1" ] && fail=1

echo
echo "=== the address it will bind ==="
ip4=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')
say "lan address" "${ip4:-unknown - set PA_LAN_IP by hand}"
if [ -n "${ip4:-}" ] && ip -4 addr show 2>/dev/null | grep -q "inet $ip4/"; then
  say "bindable" "yes, this machine owns $ip4"
else
  bad "bindable" "compose binds :80/:443/:3100 on that address - it must be one of this host's own"
fi

echo
if [ "$fail" = "0" ]; then
  echo "READY: copy the bundle here and run ./import-portable.sh"
else
  echo "NOT READY: fix the lines marked above first (or set PA_LAN_IP=127.0.0.1 to test without LAN ports)"
fi
exit "$fail"
