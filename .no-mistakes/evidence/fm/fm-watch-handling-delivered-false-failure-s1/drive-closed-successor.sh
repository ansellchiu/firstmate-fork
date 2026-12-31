#!/usr/bin/env bash
# Live drive: real bin/fm-watch-arm.sh + bin/fm-watch.sh + bin/fm-wake-drain.sh in a
# marked disposable lab home (bin/fm-lab-home.sh). Reproduces Pi's restoration:
# a watcher closes (downtime), a successor is armed with FM_WATCH_PREDECESSOR_ARM_PID
# (prints recovery-generation=G), then Pi runs --handling-delivered G --watcher-pid <successor>.
# Usage: drive.sh <lab-home> <case>
#   wake-close         successor delivers its own real wake and closes; confirm after
#   stop-close-ack     successor closes (owner stop); drain acks G; confirm after
#   ack-then-wake      drain acks G while successor live; successor closes on a wake; confirm after
#   newer-holder       successor closes (stop); a newer successor holds the lock; confirm after
#   live-happy         confirm while the successor is still alive and holds the lock
#   dead-holder        successor SIGKILLed so it dies still holding the lock; confirm after
#   identity-mismatch  lock names the live successor under a foreign identity; confirm
#   garbage-marker     successor closed; marker unreadable; confirm after
set -u
LAB=$1; CASE=$2
W={run-worktree}
cd "$W"
run() { env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE \
  -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE FM_HOME="$LAB" "$@"; }
S="$LAB/state"
show() { echo "  marker: $(cat "$S/.watcher-down" 2>/dev/null || echo '<none>') | lock pid: $(cat "$S/.watch.lock/pid" 2>/dev/null || echo '<no lock>')"; }
wait_started() { for _ in $(seq 1 200); do grep -q '^watcher: \(started\|attached\|FAILED\)' "$1" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
wait_dead() { for _ in $(seq 1 150); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; return 1; }
real_wake() { printf 'done: lab fixture task %s finished\n' "$1" > "$S/labtask-$1.status"; }

echo "### case: $CASE  (script: $(git -C "$W" log -1 --format=%h -- bin/fm-watch-arm.sh) $(git -C "$W" diff --quiet -- bin/fm-watch-arm.sh && echo clean || echo 'WORKTREE-MODIFIED(base copy)'))"
echo "== arm a first real watcher cycle, then stop it (publishes downtime)"
run bin/fm-watch-arm.sh > "$LAB/arm1.out" 2>&1 & ARM1=$!
wait_started "$LAB/arm1.out"; head -1 "$LAB/arm1.out"
run bin/fm-watch-arm.sh --stop; wait "$ARM1" 2>/dev/null; show
echo "== re-arm the successor as Pi's restoration does"
FM_WATCH_PREDECESSOR_ARM_PID=$ARM1 run bin/fm-watch-arm.sh > "$LAB/arm2.out" 2>&1 & ARM2=$!
wait_started "$LAB/arm2.out"
LINE=$(grep -m1 '^watcher: started pid=' "$LAB/arm2.out"); echo "  $LINE"
PID=$(printf '%s' "$LINE" | sed -n 's/^watcher: started pid=\([0-9]*\).*/\1/p')
GEN=$(printf '%s' "$LINE" | sed -n 's/.* recovery-generation=\([A-Za-z0-9._-]*\)$/\1/p')
[ -n "$GEN" ] || { echo "  NO recovery-generation reported"; exit 9; }
show
case $CASE in
  wake-close) echo "== successor delivers a real wake and closes"; real_wake 1; wait_dead "$PID"; wait "$ARM2"; echo "  arm2 exit=$?"; sed 's/^/    /' "$LAB/arm2.out" ;;
  stop-close-ack|newer-holder|garbage-marker) echo "== successor cycle closes (owner stop)"; run bin/fm-watch-arm.sh --stop; wait "$ARM2" 2>/dev/null ;;
  ack-then-wake)
    echo "== drain presents and acknowledges G while the successor is live"
    run bin/fm-wake-drain.sh >/dev/null 2>&1; run bin/fm-wake-drain.sh --ack-through 0 --recovery-generation "$GEN" 2>&1 | sed 's/^/    /'; show
    echo "== successor delivers a real wake and closes"; real_wake 2; wait_dead "$PID"; wait "$ARM2"; echo "  arm2 exit=$?"; sed 's/^/    /' "$LAB/arm2.out" ;;
  dead-holder) echo "== successor watcher SIGKILLed (dies holding the lock)"; kill -KILL "$PID"; wait_dead "$PID"; sleep 0.3 ;;
  identity-mismatch) echo "== lock re-stamped with a foreign identity for the live successor"; printf 'foreign-identity\n' > "$S/.watch.lock/pid-identity" ;;
  live-happy) : ;;
esac
echo "  successor alive? $(kill -0 "$PID" 2>/dev/null && echo yes || echo no)"; show
case $CASE in
  stop-close-ack) echo "== drain acknowledges that same generation G"; run bin/fm-wake-drain.sh >/dev/null 2>&1; run bin/fm-wake-drain.sh --ack-through 0 --recovery-generation "$GEN" 2>&1 | sed 's/^/    /'; show ;;
  newer-holder) echo "== a newer successor now holds the lock"; run bin/fm-watch-arm.sh > "$LAB/arm3.out" 2>&1 & ARM3=$!; wait_started "$LAB/arm3.out"; head -1 "$LAB/arm3.out" | sed 's/^/    /'; show ;;
  garbage-marker) echo "== marker becomes unreadable"; printf 'garbage\n' > "$S/.watcher-down"; show ;;
esac
echo "== Pi confirmation: --handling-delivered $GEN --watcher-pid $PID"
BEFORE=$(cat "$S/.watcher-down" 2>/dev/null)
run bin/fm-watch-arm.sh --handling-delivered "$GEN" --watcher-pid "$PID" 2>"$LAB/confirm.err"; RC=$?
AFTER=$(cat "$S/.watcher-down" 2>/dev/null)
echo "  RESULT exit=$RC stderr=[$(tr '\n' ' ' < "$LAB/confirm.err")]"
echo "  marker before=$BEFORE after=$AFTER $([ "$BEFORE" = "$AFTER" ] && echo '(unchanged)' || echo '(CHANGED)')"
case $RC in 0) echo "  Pi routes: confirmed - no failure appendix";; 3) echo "  Pi routes: superseded - no failure appendix";; *) echo "  Pi routes: REJECTED - appends 'watcher: FAILED - handling delivery confirmation was rejected (status=$RC ...)'";; esac
# teardown any still-live watchers in this lab
[ "$CASE" = live-happy ] || [ "$CASE" = identity-mismatch ] || [ "$CASE" = newer-holder ] || exit 0
[ "$CASE" = identity-mismatch ] && kill -TERM "$PID" 2>/dev/null
run bin/fm-watch-arm.sh --stop >/dev/null 2>&1; wait 2>/dev/null; exit 0
