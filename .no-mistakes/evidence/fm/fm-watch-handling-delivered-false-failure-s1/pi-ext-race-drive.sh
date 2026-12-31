#!/usr/bin/env bash
# Usage: pi-ext-race-drive.sh <noack|ack>
set -u
W={run-worktree}; E=~/.no-mistakes/evidence/01MB4YW93K24NEGQN80FDW78SQ; MODE=$1
cd "$W"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd -P); bin/fm-lab-home.sh create "$LAB" >/dev/null
REPO=$(mktemp -d "${TMPDIR:-/tmp}/fm-labrepo.XXXXXX")
ROOT=$W; EXT=$W/.pi/extensions/fm-primary-pi-watch.ts
eval "$(sed -n '120,168p' tests/fm-pi-watch-extension.test.sh)"
install_pi_watch_extension_fixture "$REPO"
cp "$E/pi-ext-race-wrapper.sh" "$REPO/bin/fm-watch-arm.sh"; chmod +x "$REPO/bin/fm-watch-arm.sh"
RACE_LOG="$LAB/race.log"; : > "$RACE_LOG"
ACK=; [ "$MODE" = ack ] && ACK=1
echo "### Pi extension race drive ($MODE); real arm script: $(git diff --quiet -- bin/fm-watch-arm.sh && echo "HEAD $(git rev-parse --short HEAD)" || echo 'BASE edbe70c2 swapped in')"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE   PLUGIN="$REPO/.pi/extensions/fm-primary-pi-watch.ts" FM_HOME="$LAB" FM_ROOT_OVERRIDE="$REPO" FM_RACE_LOG="$RACE_LOG" FM_RACE_ACK="$ACK"   FM_WATCH_EXTENSION_LOG_KEEP_LINES=50 NODE_NO_WARNINGS=1 timeout 150 node "$E/pi-ext-race-host.mjs" 2>&1
echo "host exit=$?"
echo "--- race log (wrapper + real confirmation) ---"; cat "$RACE_LOG"
echo "--- Pi extension diagnostic log (state/.watch-extension.log) ---"; cat "$LAB/state/.watch-extension.log" 2>/dev/null
# teardown: stop this lab's watcher via the real home-scoped stop, then remove everything
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE FM_HOME="$LAB" bin/fm-watch-arm.sh --stop >/dev/null 2>&1
sleep 1; pkill -f "$LAB" 2>/dev/null; pkill -f "$REPO" 2>/dev/null; sleep 0.5
pgrep -fl "$LAB|$REPO" && echo "LEFTOVER PROCESSES" || echo "teardown: no leftover lab processes"
rm -rf "$LAB" "$REPO"
