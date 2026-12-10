#!/bin/bash
# Take the sign-in display down when the interactive sign-in finishes.
# Bounded: never runs longer than 20 minutes even if something is stuck.

# vnc-up runs a moment before the sign-in process is launched, so wait for it
# to appear before deciding there is nothing to watch.
started=0
for _ in $(seq 1 24); do
  if pgrep -f 'signin\.ps1' > /dev/null 2>&1 \
     || pgrep -f 'login\.py' > /dev/null 2>&1 \
     || pgrep -f 'chrome-linux64/chrome' > /dev/null 2>&1; then
    started=1
    break
  fi
  sleep 5
done

if [ "$started" = "1" ]; then
  deadline=$(( $(date +%s) + 1200 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! pgrep -f 'signin\.ps1' > /dev/null 2>&1 \
       && ! pgrep -f 'login\.py' > /dev/null 2>&1 \
       && ! pgrep -f 'chrome-linux64/chrome' > /dev/null 2>&1; then
      break
    fi
    sleep 5
  done
fi

# A short grace period so a token write finishes before the display goes.
sleep 45
/usr/local/bin/vnc-down.sh > /dev/null 2>&1
