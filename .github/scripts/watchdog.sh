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
    if ((seen == 0)) && grep -q "$pattern" "$log"; then
      seen=$SECONDS
      # the nonempty lines up to the last match
      lines=$(awk -v p="$pattern" 'NF { n++ } $0 ~ p { m = n } END { print m + 0 }' "$log")
    fi
    # any output after the pattern is a result: the run is going, so the
    # watchdog leaves it alone from then on
    if ((seen > 0)) && (($(grep -c . "$log") > lines)); then break; fi
    if ((seen > 0 && SECONDS - seen >= limit)); then
      echo "::warning::no result ${limit}s after '$pattern' (try $try of $tries); stopping it"
      # the processes at the hang, for the cause
      ps -eo pid,ppid,pgid,sid,stat,etime,pcpu,rss,comm | grep -iE '^ *PID|chrom|dart|flutter'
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
