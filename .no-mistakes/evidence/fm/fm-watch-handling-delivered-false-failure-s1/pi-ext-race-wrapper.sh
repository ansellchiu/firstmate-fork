#!/usr/bin/env bash
# Lab-repo bin/fm-watch-arm.sh: execs the REAL worktree script for every mode. Only for
# --handling-delivered it first forces the suspected ordering - the named successor delivers its
# own real wake and closes (and optionally the real drain acknowledges the generation) - then runs
# the real confirmation.
REAL={run-worktree}/bin/fm-watch-arm.sh
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_GATE_REFUSE_BYPASS NO_MISTAKES_GATE
if [ "${1:-}" = --handling-delivered ] && [ ! -e "$FM_RACE_LOG.forced" ]; then
  : > "$FM_RACE_LOG.forced"
  gen=$2 pid=$4 S="$FM_HOME/state"
  echo "confirm requested generation=$gen watcherPid=$pid marker=$(cat "$S/.watcher-down" 2>/dev/null) lockpid=$(cat "$S/.watch.lock/pid" 2>/dev/null)" >> "$FM_RACE_LOG"
  if [ "${FM_RACE_ACK:-}" = 1 ]; then
    bash {run-worktree}/bin/fm-wake-drain.sh >/dev/null 2>&1
    bash {run-worktree}/bin/fm-wake-drain.sh --ack-through 999999 --recovery-generation "$gen" >> "$FM_RACE_LOG" 2>&1
    echo "drain acknowledged generation while successor live: marker=$(cat "$S/.watcher-down" 2>/dev/null)" >> "$FM_RACE_LOG"
  fi
  printf 'done: forced successor close\n' > "$S/race.status"
  for _ in $(seq 1 300); do
    if ! kill -0 "$pid" 2>/dev/null && [ "$(cat "$S/.watch.lock/pid" 2>/dev/null)" != "$pid" ]; then break; fi
    sleep 0.1
  done
  echo "successor closed first: alive=$(kill -0 "$pid" 2>/dev/null && echo yes || echo no) lockpid=$(cat "$S/.watch.lock/pid" 2>/dev/null || echo none) marker=$(cat "$S/.watcher-down" 2>/dev/null)" >> "$FM_RACE_LOG"
  bash "$REAL" "$@" 2>>"$FM_RACE_LOG"; rc=$?
  echo "confirm rc=$rc" >> "$FM_RACE_LOG"; exit $rc
fi
[ "${1:-}" = --handling-delivered ] && echo "later confirmation (not forced) generation=$2 watcherPid=$4" >> "$FM_RACE_LOG"
exec bash "$REAL" "$@"
