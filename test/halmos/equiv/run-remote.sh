#!/usr/bin/env bash
# Halmos on a remote host, only through the resource-capped wrapper halmos-run.sh (in this directory: start
# rsyncs it to the host with the worktree), detached. FV_HOST is the host's ssh destination ([user@]host or an
# ssh config alias); it has no default and every command needs it.
#
#   run-remote.sh start <name> <timeout-s> <contract-regex> <function-regex> [extra halmos flags...]
#       rsync this worktree to ~/fv/work/<name>, start one detached halmos run, print the remote log path
#   run-remote.sh tail  <log> [lines]        last lines of a remote log (default 30)
#   run-remote.sh wait  <log> [max-s]        poll until the log has FV-EXIT (default 540 s), then tail it
#   run-remote.sh fetch <log> [dest-dir]     copy a remote log here (default .)
#   run-remote.sh status [name]              halmos runs on the host (of <name> only, if given)
#   run-remote.sh clean <name>               rm -rf ~/fv/work/<name> (logs stay in ~/fv/logs)
#
# <name>: the work dir on the host, ~/fv/work/<name>. <function-regex> goes to halmos --match-test, which
# searches the function SIGNATURE: '^check_equiv_transfer[(]', '^check_equiv_(transfer|approve)[(]', '^mut_'.
# Start it with ^, else halmos prepends '(check|invariant)_.*' to it.
# Default flags (append yours, e.g. --solver-timeout-branching 1s, --solver z3, --early-exit, -vv, -st; keep
# --loop high, see DEFAULT_FLAGS):
#   --storage-layout=generic --loop 100000 --solver-timeout-assertion 120s --solver-max-memory 3000
#   --solver-threads 2
# The log ends with "FV-EXIT <code>": 0 all pass, 1 a failure or counterexample (read the log), 137 killed
# (the timeout or the 16 GB cap), 3 the guard refused (low disk / RAM), 2 no project dir. halmos-run.sh runs
# at most FV_SLOTS (default 3) halmos processes on the host at once; the others wait for a free slot.
set -euo pipefail

usage() { awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0"; }
if [[ -z ${FV_HOST:-} || $FV_HOST == -* ]]; then
  echo "run-remote.sh: set FV_HOST to the halmos host's ssh destination ([user@]host); there is no default" >&2
  usage >&2
  exit 2
fi
HOST=$FV_HOST
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# --loop: halmos counts every undecided JUMPI by (pc, return addresses on the stack) and cuts a direction after
# --loop visits; the harness repeats such JUMPIs (picks, per-key asserts, per-pool checks) far more than the
# default 2 times, and cut paths only show as a "loop unrolling bound" warning. The harness has no
# symbolically bounded loop, so the bound is only a backstop: keep the warning out of every log.
DEFAULT_FLAGS=(--storage-layout=generic --loop 100000 --solver-timeout-assertion 120s --solver-max-memory 3000 --solver-threads 2)

die() { echo "run-remote.sh: $*" >&2; exit 2; }
check_name() { [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] || die "bad name '$1' (letters, digits, . _ -)"; }
# a log as printed by start (~/fv/logs/<file>.log; a local shell may have expanded the ~) or just <file>.log
check_log() { [[ $1 =~ (^|/)(fv/logs/)?[A-Za-z0-9._-]+\.log$ ]] || die "bad log path '$1' (~/fv/logs/<file>.log)"; }
remote_log() { echo "fv/logs/${1##*/}"; } # relative to the remote home

cmd=${1:-}; shift || true
case $cmd in
start)
  [[ $# -ge 4 ]] || die "start <name> <timeout-s> <contract-regex> <function-regex> [flags...]"
  name=$1 timeout=$2 contract=$3 function=$4; shift 4
  check_name "$name"
  [[ $timeout =~ ^[0-9]+$ ]] || die "timeout must be seconds"
  # rsync creates only the last directory of its destination path
  "${SSH[@]}" mkdir -p fv/work fv/logs
  rsync -az --delete --exclude out --exclude cache --exclude .git --exclude .solidity-auditor \
    --exclude .superpowers "$ROOT/" "$HOST:fv/work/$name/"
  log="fv/logs/$name-$(date +%Y%m%d-%H%M%S)-$$.log"
  # paths relative to the remote home; the remote script records the command, then detaches the wrapper
  args=(bash "fv/work/$name/test/halmos/equiv/halmos-run.sh" "fv/work/$name" "$timeout"
    --match-contract "$contract" --match-test "$function" "${DEFAULT_FLAGS[@]}" "$@")
  "${SSH[@]}" "bash -s -- $(printf '%q ' "$log" "${args[@]}")" <<'REMOTE'
log=$1; shift
mkdir -p ~/fv/logs && cd ~
# forge links \`new X()\` in tests through vm.deployCode by default, a cheatcode halmos 0.3.3 lacks
export FOUNDRY_DYNAMIC_TEST_LINKING=false
{ printf 'FV-CMD'; printf ' %q' "$@"; printf '\n'; } >"$log"
nohup "$@" >>"$log" 2>&1 </dev/null &
REMOTE
  echo "~/$log"
  ;;
tail)
  [[ $# -ge 1 ]] || die "tail <log> [lines]"
  check_log "$1"
  "${SSH[@]}" "tail -n ${2:-30} ~/$(remote_log "$1")"
  ;;
wait)
  [[ $# -ge 1 ]] || die "wait <log> [max-s]"
  check_log "$1"
  max=${2:-540} start=$SECONDS
  until "${SSH[@]}" "grep -q '^FV-EXIT' ~/$(remote_log "$1")"; do
    (( SECONDS - start < max )) || { echo "still running after ${max}s: $1"; exit 4; }
    sleep 20
  done
  "${SSH[@]}" "tail -n 40 ~/$(remote_log "$1")"
  ;;
fetch)
  [[ $# -ge 1 ]] || die "fetch <log> [dest-dir]"
  check_log "$1"
  rsync -az "$HOST:$(remote_log "$1")" "${2:-.}/"
  ;;
status)
  "${SSH[@]}" "pgrep -af 'halmos-run.sh' | grep -v pgrep | grep -- \"${1:-fv/work}\" || echo 'no runs'; \
    for s in ~/fv/locks/slot*; do flock -n \"\$s\" true && echo \"\$(basename \$s) free\" || echo \"\$(basename \$s) busy\"; done"
  ;;
clean)
  [[ $# -eq 1 ]] || die "clean <name>"
  check_name "$1"
  "${SSH[@]}" "rm -rf ~/fv/work/$1"
  ;;
*)
  usage
  exit 2
  ;;
esac
