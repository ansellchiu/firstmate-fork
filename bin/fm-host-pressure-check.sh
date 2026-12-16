#!/usr/bin/env bash
# macOS host pressure check for the custom watcher cadence.
# Usage: fm-host-pressure-check.sh [check]
# Run from a registered state/*.check.sh shim with FM_HOME set to the owning
# home. Samples at least five minutes apart and keeps its history in
# state/.host-pressure-check. A reboot, backward clock step, or gap longer
# than max(20 minutes, twice FM_CHECK_INTERVAL) starts a new series.
# Unavailable inputs leave history alone.
# Warn on two consecutive observations of any of:
#   - one-minute load at least max(4, logical CPUs - 2), or a process at >=150% CPU
#   - elevated macOS memory pressure, or swap at least 85% used
#   - swap 512 MiB over the series low, or process count at least 100 and 15% above it
# Prints one line for newly sustained conditions; a healthy observation
# rearms each condition independently. Does not change the host or sample Linux.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
RECORD="$STATE/.host-pressure-check"
LOCK="$RECORD.lock"
MIN_INTERVAL=300
MAX_INTERVAL=1200

sample() {
  local cpus load pressure swap swap_used swap_total boot processes
  cpus=$(sysctl -n hw.logicalcpu) || return 1
  load=$(sysctl -n vm.loadavg) || return 1
  pressure=$(sysctl -n kern.memorystatus_vm_pressure_level) || return 1
  swap=$(sysctl -n vm.swapusage) || return 1
  boot=$(sysctl -n kern.boottime) || return 1
  processes=$(ps -axww -o pid=,pcpu=,comm=) || return 1

  [[ "$cpus" =~ ^[1-9][0-9]*$ && "$load" =~ ^\{[[:space:]]+([0-9]+)\.[0-9]+ ]] || return 1
  LOAD=${BASH_REMATCH[1]}
  LOAD_LIMIT=$((cpus - 2))
  [ "$LOAD_LIMIT" -ge 4 ] || LOAD_LIMIT=4
  case "$pressure" in 1|2|4) PRESSURE=$pressure ;; *) return 1 ;; esac
  [[ "$boot" =~ sec[[:space:]]*=[[:space:]]*([1-9][0-9]*) ]] || return 1
  BOOT=${BASH_REMATCH[1]}
  [[ "$swap" =~ total[[:space:]]*=[[:space:]]*([0-9]+)\.[0-9]+M[[:space:]]+used[[:space:]]*=[[:space:]]*([0-9]+)\.[0-9]+M ]] || return 1
  swap_total=${BASH_REMATCH[1]}
  swap_used=${BASH_REMATCH[2]}
  SWAP_USED=$swap_used
  SWAP_PCT=0
  if [ "$swap_total" -gt 0 ]; then SWAP_PCT=$((100 * swap_used / swap_total)); fi

  read -r PROCESS_COUNT CPU PID COMMAND < <(awk '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+([.][0-9]+)?$/ && NF >= 3 {
      count++
      if (count == 1 || $2 + 0 > max) {
        max = $2 + 0
        pid = $1
        name = $0
        sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9.]+[[:space:]]+/, "", name)
        gsub(/[[:cntrl:]]/, " ", name)
      }
    }
    END { if (count) printf "%d %d %s %.100s\n", count, max, pid, name }
  ' <<< "$processes")
}

check() {
  local now previous=0 prior_boot=0 low_swap=0 low_procs=0 previous_hits=000000 active=000000
  local hits='' next_active='' findings='' i detail age max_interval=$MAX_INTERVAL
  local -a threshold details
  [ "$(uname -s)" = Darwin ] || return 0
  [ -d "$STATE" ] && [ ! -L "$STATE" ] && [ ! -L "$RECORD" ] || return 1
  if [ -e "$RECORD" ] && [ ! -f "$RECORD" ]; then return 1; fi
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  fm_lock_try_acquire "$LOCK" || return 0
  RECORD_TMP=
  trap 'if [ -n "$RECORD_TMP" ]; then rm -f -- "$RECORD_TMP"; fi; fm_lock_release "$LOCK"' EXIT
  trap 'exit 1' HUP INT TERM

  now=$(date +%s) || return 1
  if [ -f "$RECORD" ]; then
    local history epoch='[1-9][0-9]{0,9}' count='(0|[1-9][0-9]{0,8})'
    history=$(< "$RECORD")
    if [[ "$history" =~ ^v1\ $epoch\ $epoch\ $count\ $count\ [01]{6}\ [01]{6}$ ]]; then
      read -r _ previous prior_boot low_swap low_procs previous_hits active <<< "$history"
    fi
  fi
  age=$((now - previous))
  if [ "$age" -ge 0 ] && [ "$age" -lt "$MIN_INTERVAL" ]; then return 0; fi
  if ! sample; then
    printf 'fm-host-pressure-check: macOS host metrics unavailable\n' >&2
    return 1
  fi

  if [[ "${FM_CHECK_INTERVAL:-}" =~ ^[1-9][0-9]{0,7}$ ]] && [ "$((2 * FM_CHECK_INTERVAL))" -gt "$max_interval" ]; then
    max_interval=$((2 * FM_CHECK_INTERVAL))
  fi
  if [ "$age" -lt 0 ] || [ "$age" -gt "$max_interval" ] || [ "$BOOT" != "$prior_boot" ]; then
    previous_hits=000000
    active=000000
    low_swap=$SWAP_USED
    low_procs=$PROCESS_COUNT
  fi
  [ "$SWAP_USED" -ge "$low_swap" ] || low_swap=$SWAP_USED
  [ "$PROCESS_COUNT" -ge "$low_procs" ] || low_procs=$PROCESS_COUNT
  local swap_growth=$((SWAP_USED - low_swap)) process_growth=$((PROCESS_COUNT - low_procs))

  threshold=(
    "$((LOAD >= LOAD_LIMIT))"
    "$((CPU >= 150))"
    "$((PRESSURE > 1))"
    "$((SWAP_PCT >= 85))"
    "$((swap_growth >= 512))"
    "$((process_growth >= 100 && 100 * process_growth >= 15 * low_procs))"
  )
  details=(
    "load $LOAD (1 min, threshold $LOAD_LIMIT)"
    "CPU $CPU% ($COMMAND, pid $PID)"
    "memory pressure level $PRESSURE"
    "swap $SWAP_PCT% used (${SWAP_USED} MiB)"
    "swap up ${swap_growth} MiB to ${SWAP_USED} MiB"
    "process count up $process_growth to $PROCESS_COUNT"
  )
  for i in "${!threshold[@]}"; do
    hits+=${threshold[i]}
    if [ "${threshold[i]}${previous_hits:i:1}" = 11 ]; then
      next_active+='1'
      if [ "${active:i:1}" = 0 ]; then
        detail=${details[i]}
        findings+="${findings:+, }$detail"
      fi
    else
      next_active+='0'
    fi
  done
  RECORD_TMP=$(umask 077; mktemp "$STATE/.host-pressure-check.XXXXXX") || return 1
  printf 'v1 %s %s %s %s %s %s\n' "$now" "$BOOT" "$low_swap" "$low_procs" "$hits" "$next_active" > "$RECORD_TMP" || return 1
  # Print before advancing the record so an interrupted publish can repeat a
  # warning but cannot record one that the watcher never received.
  if [ -n "$findings" ]; then printf 'host-pressure: sustained %s\n' "$findings" || return 1; fi
  mv -f -- "$RECORD_TMP" "$RECORD" || return 1
  RECORD_TMP=
}

case "${1:-check}" in
  check) [ "$#" -le 1 ] && check ;;
  -h|--help) sed -n '2,/^set -u/{ /^#/s/^# *//p; }' "$0" ;;
  *) printf 'usage: fm-host-pressure-check.sh [check]\n' >&2; exit 2 ;;
esac
