#!/usr/bin/env bash
# usage: watchdog.sh PATTERN SECONDS TRIES COMMAND...
# Runs COMMAND, at most TRIES times. A run that is still going SECONDS after
# its output last matched PATTERN is stopped and counts as a hang; the next
# try starts. The exit status is that of the first run that ends by itself.
set -uo pipefail
# job control puts each run in a process group of its own, which a hang stops whole
set -m
pattern=$1 limit=$2 tries=$3
shift 3
for ((try = 1; try <= tries; try++)); do
  log=$(mktemp)
  "$@" > >(tee "$log") 2>&1 &
  pid=$!
  hung=false
  seen=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    if ((seen == 0)) && grep -q "$pattern" "$log"; then seen=$SECONDS; fi
    if ((seen > 0 && SECONDS - seen >= limit)); then
      echo "::warning::no result ${limit}s after '$pattern' (try $try of $tries); stopping it"
      kill -TERM -- "-$pid" 2>/dev/null
      sleep 5
      kill -KILL -- "-$pid" 2>/dev/null
      hung=true
      break
    fi
  done
  wait "$pid"
  status=$?
  rm -f "$log"
  $hung || exit "$status"
done
echo "::error::the command hung in each of $tries tries"
exit 1
