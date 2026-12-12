#!/usr/bin/env bash
# Live driver: a disposable lab home, a real tasks-axi backlog, and real
# fm-progress-sweep.sh / fm-supervise-daemon.sh classify_stale over synthetic
# status logs. Usage: drive-ruling-wait.sh <repo-root>
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
trap 'rm -rf "$LAB"' EXIT
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/tmux"
export TMUX_TMPDIR="$LAB/tmux"; unset TMUX
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$LAB"
OLD=$(( $(date +%s) - 7200 ))
UNTIL=$(date -u -r $(( $(date +%s) + 86400 )) +%Y-%m-%dT%H:%MZ)
axi() { "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null || { echo "tasks-axi $* failed"; exit 1; }; }

declare -A LOGS
LOGS[s1-wait-ruling]=$'needs-decision [key=billing]: need billing approval to continue\nresolved [key=billing]: answered: awaiting captain billing approval'
LOGS[s2-answer-ruling]=$'needs-decision [key=api]: REST or gRPC?\nresolved [key=api]: answered: use REST'
LOGS[s3a-negated-stop-waiting]=$'needs-decision [key=api]: vendor still down\nresolved [key=api]: answered: stop waiting on the vendor, use the mock'
LOGS[s3b-negated-no-longer]=$'needs-decision [key=legal]: legal review pending\nresolved [key=legal]: answered: no longer awaiting legal; ship it'
LOGS[s4-retract-same-key]=$'paused [key=x]: awaiting legal\nresolved [key=x]: answered: awaiting legal sign-off still'
LOGS[s5-other-key-pause]=$'needs-decision [key=y]: pick plan\npaused [key=x]: awaiting legal\nresolved [key=x]: answered: cleared\nresolved [key=y]: answered: awaiting captain billing approval'
LOGS[s6-older-ruling-not-newest]=$'needs-decision [key=a]: q1\nneeds-decision [key=b]: q2\nresolved [key=a]: answered: awaiting vendor quota\nresolved [key=b]: answered: use REST'
LOGS[s7-until-carried]="needs-decision [key=ci]: CI vendor outage
resolved [key=ci]: answered: waiting on vendor CI restore until $UNTIL"
# s8: the wait ruling is newest, but 250 resolved lines push the opener past the 200-line tail window
s8=$'needs-decision [key=z]: registry mirror down'
for i in $(seq 1 250); do s8="$s8"$'\n'"resolved [key=k$i]: answered: noted $i"; done
s8="$s8"$'\n''resolved [key=z]: answered: external wait on the registry mirror'
LOGS[s8-wide-window]=$s8

ids=(s1-wait-ruling s2-answer-ruling s3a-negated-stop-waiting s3b-negated-no-longer s4-retract-same-key s5-other-key-pause s6-older-ruling-not-newest s7-until-carried s8-wide-window)
n=0
for id in "${ids[@]}"; do
  n=$((n+1))
  axi add "$id" "Row $id" --kind ship --repo demo
  axi start "$id"
  printf 'window=%%90%s\nbackend=tmux\nkind=ship\nmode=no-mistakes\nyolo=off\n' "$n" > "$LAB/state/$id.meta"
  printf '%s\n' "${LOGS[$id]}" > "$LAB/state/$id.status"
  touch -t "$(date -r "$OLD" +%Y%m%d%H%M.%S)" "$LAB/state/$id.meta" "$LAB/state/$id.status"
done

echo "=== fm-progress-sweep.sh --all (lab home $LAB) ==="
"$ROOT/bin/fm-progress-sweep.sh" --all; echo "exit=$?"

echo; echo "=== status_declared_wait_line + daemon classify_stale per task ==="
for id in "${ids[@]}"; do
  ( . "$ROOT/bin/fm-supervise-daemon.sh"
    STATE="$LAB/state"
    w=$(grep '^window=' "$LAB/state/$id.meta" | cut -d= -f2)
    dl=$(status_declared_wait_line "$LAB/state/$id.status")
    until_epoch=$(status_paused_until "$dl" 2>/dev/null || true)
    verdict=$(FM_STATE_OVERRIDE="$LAB/state" classify_stale "$w" "$LAB/state" 2>/dev/null)
    printf -- '--- %s\n  last status: %s\n  declared wait: %s\n  until epoch: %s\n  daemon classify_stale: %s\n' \
      "$id" "$(tail -n1 "$LAB/state/$id.status")" "${dl:-<none>}" "${until_epoch:-<none>}" "$verdict" )
done
