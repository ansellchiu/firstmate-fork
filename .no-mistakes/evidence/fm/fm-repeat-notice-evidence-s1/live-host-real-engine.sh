#!/usr/bin/env bash
# Live drive: real bin/fm-supervision-host.sh + real headless Claude engine in a
# disposable marked lab home (a copy of the gate worktree tree). Proves the
# outcome row records the pre-decision evidence frozen at wake acceptance.
set -u
ROOT=$1; OUT=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd -P "$LAB" && pwd -P)
FM="$LAB/fm"
mkdir -p "$LAB/harness" "$LAB/tmuxbin"
"$ROOT/bin/fm-lab-home.sh" create "$FM" >/dev/null || { echo "lab create failed"; exit 1; }
ln -s /bin/bash "$LAB/harness/claude"; FAKE_CLAUDE="$LAB/harness/claude"
stop_lab() {
  local pid
  if [ -f "$FM/state/.supervision-host" ]; then
    pid=$(awk -F '\t' '$1 == "host" { print $2; exit }' "$FM/state/.supervision-host")
    [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true; sleep 2
  fi
  pid=$(cat "$FM/state/.watch.lock/pid" 2>/dev/null || true); [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  while IFS= read -r pid; do [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true; done < "$LAB/claude-pids" 2>/dev/null || true
  sleep 1; rm -rf "$LAB"
}
trap stop_lab EXIT
git -C "$ROOT" ls-files -z -co --exclude-standard | (cd "$ROOT" && tar --null -T - -cf -) | (cd "$FM" && tar -xf -)
git -C "$FM" init -q -b main; git -C "$FM" add -A >/dev/null
git -C "$FM" -c user.name=fmlab -c user.email=fmlab@example.invalid commit -q -m lab
mkdir -p "$FM/state" "$FM/config"; : > "$FM/config/supervision-host"
printf '#!/usr/bin/env bash\nexit 1\n' > "$LAB/tmuxbin/tmux"; chmod +x "$LAB/tmuxbin/tmux"
HEADA=$(printf 'a%.0s' $(seq 40)); HEADC=$(printf 'c%.0s' $(seq 40))
printf 'project=demo\nwindow=fm-demo\nharness=claude\nkind=ship\npr_head=%s\n' "$HEADA" > "$FM/state/demo.meta"
FM_HOME="$FM" "$FM/bin/fm-afk-contract.sh" enter --words 'Watch the fleet. Merge nothing and dispatch nothing.' >/dev/null || { echo "afk enter failed"; exit 1; }
export FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_SUPERVISION_ENGINE_CLAUDE_BIN FM_SUPERVISION_ACTOR FM_BRANCH_REPORT_TURN FM_LEASE_HOLDER_PID PI_CODING_AGENT
FM_HOME="$FM" PATH="$LAB/tmuxbin:$PATH" "$FAKE_CLAUDE" -c '
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"; printf "%s\n" "$$" >> "$1/claude-pids"
  "$FM_HOME/bin/fm-supervision-host.sh" park > "$1/host.out" 2>&1; printf "%s\n" "$?" > "$1/host.rc"
' _ "$LAB" 2>> "$LAB/harness.err" &
wu() { local l=$1 i=0; shift; while [ $i -lt $l ]; do "$@" && return 0; sleep 0.1; i=$((i+1)); done; return 1; }
watcher_live() { local p; p=$(cat "$FM/state/.watch.lock/pid" 2>/dev/null) || return 1; [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }
settled() { grep -qE '	(handled|failed)	' "$FM/state/.supervision-host.log" 2>/dev/null || [ -s "$LAB/host.rc" ]; }
turn_frozen() { grep -q '^predecision=demo ' "$FM/state/.supervision-host-turn" 2>/dev/null; }
echo "# claude: $(claude --version 2>/dev/null | head -n1)"
wu 300 watcher_live || { echo "FAIL: no watcher"; cat "$LAB/host.out"; exit 1; }
echo "# wake: append a declared paused wait to demo.status"
printf 'paused [wait=job] [at=%s]: waiting on CI until 2030-01-01T00:00Z\n' "$(date +%s)" | tee -a "$FM/state/demo.status"
wu 600 turn_frozen || { echo "FAIL: host never froze evidence into its turn record"; cat "$LAB/host.out" "$FM/state/.supervision-host.log"; exit 1; }
# Decision-time proof: change the recorded PR head while the engine is still deciding.
printf 'pr_head=%s\n' "$HEADC" >> "$FM/state/demo.meta"
echo "# mutated pr_head to $HEADC after acceptance, before the engine reported (outcomes so far: $(wc -l < "$FM/state/branch-outcomes.jsonl" 2>/dev/null || echo 0))"
echo "--- host turn record (.supervision-host-turn) at acceptance"; cat "$FM/state/.supervision-host-turn"
wu 3000 settled || { echo "FAIL: engine turn never settled"; cat "$LAB/host.out" "$FM/state/.supervision-host.log"; exit 1; }
echo "--- host log"; cat "$FM/state/.supervision-host.log"
echo "--- host.rc (empty = main never woken): $(cat "$LAB/host.rc" 2>/dev/null)"
echo "--- outcome store"; jq -c . "$FM/state/branch-outcomes.jsonl"
echo "--- outcome store list (reader validates mixed rows)"; FM_HOME="$FM" "$FM/bin/fm-branch-outcome.sh" list | jq -c '{seq,task,verdict,summary,active_pid_set_hash,pr_head_sha,wait_expiry_epoch}'; echo "list rc=${PIPESTATUS[0]}"
echo "--- live snapshot now (append-time state)"; FM_HOME="$FM" "$FM/bin/fm-repeat-notice-evidence.sh" snapshot demo
row=$(grep '"task":"demo"' "$FM/state/branch-outcomes.jsonl" | tail -n1)
if printf '%s' "$row" | jq -e --arg a "$HEADA" '.pr_head_sha == $a and .wait_expiry_epoch == 1893456000 and .active_pid_set_hash == null and .statusEndpoint > 0 and (.wake|length>0)' >/dev/null; then
  echo "RESULT: PASS row carries decision-time evidence (pr_head A, wait 2030-01-01) not append-time head C"
else echo "RESULT: FAIL row=$row"; fi
# Where did the evidence go? never into the engine's wake text
sess=$(sed -n 's/^session=//p' "$FM/state/.supervision-host-engine" 2>/dev/null)
tr=$(ls ~/.claude/projects/*/"$sess".jsonl 2>/dev/null | head -n1)
if [ -n "$tr" ]; then
  echo "--- engine transcript: first user message mentions evidence fields? $(jq -r 'select(.type=="user") | .message.content | if type=="string" then . else (map(.text? // "")|join(" ")) end' "$tr" | head -c 20000 | grep -cE 'predecision=|pr_head_sha|active_pid_set_hash|wait_expiry_epoch')"
  echo "--- engine's report command(s):"; grep -o 'fm-branch-report.sh[^"]*' "$tr" | head -3
fi
