#!/usr/bin/env bash
# drive.sh <name> <ext-rev> <queue-kind> <provider-mode> <prompt> [extra pi args...]
set -u
WT={run-worktree}
LAB=/var/folders/52/xcqf00nn5kd1k_zk6377bs340000gn/T//fm-lab.fepKRQ
EV=~/.no-mistakes/evidence/01MB4Y5V73VW4EVNSZWRH5XDKQ
name=$1 rev=$2 queue=$3 mode=$4 prompt=$5; shift 5
run="$LAB/run-$name"; project="$run/project"; home="$run/home"
rm -rf "$run"; mkdir -p "$project/.pi/extensions/lib" "$project/bin" "$run/config" "$run/sessions" "$LAB/tmux"
"$WT/bin/fm-lab-home.sh" create "$home" >/dev/null || exit 1
git init -q -b main "$project"; git -C "$project" config user.email lab@example.invalid; git -C "$project" config user.name lab
printf '# Bearings displacement lab\n' > "$project/AGENTS.md"
if [ "$rev" = head ]; then cp "$WT/.pi/extensions/fm-primary-turnend-guard.ts" "$project/.pi/extensions/"
else git -C "$WT" show "$rev:.pi/extensions/fm-primary-turnend-guard.ts" > "$project/.pi/extensions/fm-primary-turnend-guard.ts"; fi
cp "$WT/.pi/extensions/lib/fm-operational-input.ts" "$WT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$project/.pi/extensions/lib/"
cp "$WT/bin/fm-operational-input.sh" "$project/bin/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$project/bin/fm-turnend-guard.sh"
cp "$LAB/scripts/runner-stub.sh" "$project/bin/fm-sessionstart-run.sh"
cp "$LAB/scripts/provider.ts" "$project/.pi/extensions/lab-local-provider.ts"
chmod +x "$project/bin/"*.sh
git -C "$project" add -A; git -C "$project" commit -q -m init
printf '%s\n' "$queue" > "$home/state/queue-kind"; printf '%s\n' "$mode" > "$home/state/provider-mode"
extra=""; for a in "$@"; do extra="$extra '$a'"; done
T() { env TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab "$@"; }
T kill-session -t "$name" 2>/dev/null
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_TASK_ID -u TMUX \
  TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab new-session -d -s "$name" -x 160 -y 50 -c "$project" \
  "env FM_HOME='$home' PI_CODING_AGENT_DIR='$run/config' PI_OFFLINE=1 pi --approve --session-dir '$run/sessions' --no-context-files --no-prompt-templates --tools bash --model lab-local/deterministic $extra; printf '\nPI_EXIT=%s\n' \$?; sleep 600"
i=0; while [ $i -lt 300 ]; do T capture-pane -p -t "$name" | grep -q 'deterministic' && [ -f "$home/state/runner-calls" ] && break; sleep 0.1; i=$((i+1)); done
sleep 1
T send-keys -t "$name" -l "$prompt"; T send-keys -t "$name" Enter
# Wait for the provider to go quiet: at least one call and no new call for 6s.
prev=-1; quiet=0; i=0
while [ $i -lt 120 ]; do
  n=$(wc -l < "$home/state/provider-calls" 2>/dev/null || echo 0); n=${n// /}
  if [ "$n" -gt 0 ] && [ "$n" = "$prev" ]; then quiet=$((quiet+1)); [ $quiet -ge 12 ] && break; else quiet=0; fi
  prev=$n; sleep 0.5; i=$((i+1))
done
T capture-pane -p -t "$name" -S -300 > "$EV/$name.pane.txt"
cp "$home/state/provider-calls" "$EV/$name.provider-calls.jsonl" 2>/dev/null || : > "$EV/$name.provider-calls.jsonl"
{ echo "pending-record-after-settle:"; cat "$home/state/.pi-pending-bearings-request" 2>/dev/null || echo "(none)"; echo; echo "runner-calls:"; cat "$home/state/runner-calls" 2>/dev/null; } > "$EV/$name.state.txt"
T kill-session -t "$name" 2>/dev/null
echo "== $name: provider calls=$(wc -l < "$EV/$name.provider-calls.jsonl" | tr -d ' ')"
