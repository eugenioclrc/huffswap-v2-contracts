#!/usr/bin/env bash
# Runs halmos on the remote host of run-remote.sh (FV_HOST) with hard resource limits (halmos and its solvers
# can eat RAM and disk). run-remote.sh rsyncs it with the worktree and starts it on the host as
#   bash fv/work/<name>/test/halmos/equiv/halmos-run.sh fv/work/<name> <timeout-seconds> <halmos args...>
# usage: halmos-run.sh <project-dir> <timeout-seconds> <halmos args...>
# The host needs Linux with a systemd user session (systemd-run --user), flock, GNU coreutils (df --output,
# timeout) and halmos on the PATH of a login shell (bash -l).
#  - at most FV_SLOTS (default 3) halmos runs at once: blocking flock slots in ~/fv/locks
#  - each run is its own systemd scope with MemoryMax=16G and no swap: only that run is killed
#  - TMPDIR on disk (/tmp can be a RAM tmpfs), deleted when the run ends
#  - refuses to start with < 40 GB free disk or < 20 GB available RAM
#  the log ends with FV-EXIT <code>, which run-remote.sh wait looks for: halmos's exit code, 137 = killed
#  (timeout or memory cap), 3 = guard refused, 2 = no project dir
set -uo pipefail
dir=$1; tmo=$2; shift 2
slots=${FV_SLOTS:-3}
mkdir -p ~/fv/locks ~/fv/tmp
while :; do
  for i in $(seq 1 "$slots"); do
    exec 9>~/fv/locks/slot$i
    if flock -n 9; then got=$i; break 2; fi
    exec 9>&-
  done
  sleep 20
done
avail_disk=$(df --output=avail -BG ~ | tail -1 | tr -dc 0-9)
avail_mem=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
if [ "$avail_disk" -lt 40 ] || [ "$avail_mem" -lt 20 ]; then
  echo "FV-GUARD: refusing to start (disk ${avail_disk}G, mem ${avail_mem}G)"; echo "FV-EXIT 3"; exit 3
fi
run_tmp=$(mktemp -d ~/fv/tmp/run.XXXXXX)
trap 'rm -rf "$run_tmp"' EXIT
echo "FV-SLOT $got tmp=$run_tmp"
cd "$dir" || { echo "FV-EXIT 2"; exit 2; }
TMPDIR="$run_tmp" systemd-run --user --scope --quiet -p MemoryMax=16G -p MemorySwapMax=0 \
  timeout --signal=KILL "$tmo" bash -lc 'halmos "$@"' halmos "$@"
rc=$?
echo "FV-EXIT $rc"
exit $rc
