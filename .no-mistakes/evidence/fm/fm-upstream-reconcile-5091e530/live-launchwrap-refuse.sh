#!/usr/bin/env bash
# Live lab drive: real fm-spawn.sh + real tmux (private fm-lab socket) + real treehouse
# (lab-private TREEHOUSE_ROOT) + real claude CLI, through an installed launch-wrap extension.
set -u
WT=$1; E=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd -P)
echo "LAB=$LAB"
"$WT/bin/fm-lab-home.sh" create "$LAB"
mkdir -p "$LAB/tmux" "$LAB/.agents/skills/coreskill" "$LAB/bin" "$LAB/treehouse"
printf '# core\n' > "$LAB/.agents/skills/coreskill/SKILL.md"
git -C "$LAB" init -q && git -C "$LAB" add -A && git -C "$LAB" -c user.name=lab -c user.email=lab@example.invalid commit -qm init
printf 'claude\n' > "$LAB/config/crew-harness"
# extension package with a launch-wrap hook whose wrapper records its argv then execs it
PKG="$LAB/exts/wrap-ext"; mkdir -p "$PKG/hooks" "$PKG/bin"
cat > "$PKG/ext.json" <<JSON
{"schema":"firstmate.ext.v1","name":"wrap-ext","version":"1.0.0","trigger":"lab launch-wrap proof","commands":[],"config":[],"state":[],"hooks":{"launch-wrap":"hooks/launch-wrap"}}
JSON
printf -- '---\nname: wrap-ext\ndescription: lab launch-wrap proof.\n---\n# wrap-ext\n' > "$PKG/SKILL.md"
cat > "$PKG/hooks/launch-wrap" <<'HK'
#!/usr/bin/env bash
case "${1:-}" in
  prefix) echo "lab: wrapper credentials unavailable" >&2; exit 3 ;;
  *) exit 0 ;;
esac
HK
cat > "$PKG/bin/wrapper" <<WR
#!/usr/bin/env bash
{ printf 'wrapper-pid=%s\n' "\$\$"; printf 'argv0=%s\n' "\$1"; printf 'argc=%s\n' "\$#"; printf 'arg:%s\n' "\$@"; } > "$LAB/wrap-marker"
exec "\$@"
WR
chmod +x "$PKG/hooks/launch-wrap" "$PKG/bin/wrapper"
git -C "$PKG" init -q && git -C "$PKG" add -A && git -C "$PKG" -c user.name=lab -c user.email=lab@example.invalid commit -qm init
echo "--- install extension"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  FM_HOME="$LAB" "$WT/bin/fm-ext.sh" install "$PKG" --home "$LAB"; echo "install rc=$?"
# project with origin
PROJ="$LAB/proj"; mkdir -p "$PROJ"; git -C "$PROJ" init -q -b main; echo hi > "$PROJ/README"; git -C "$PROJ" add -A; git -C "$PROJ" -c user.name=lab -c user.email=lab@example.invalid commit -qm init
git clone -q --bare "$PROJ" "$LAB/proj.origin.git"; git -C "$PROJ" remote add origin "$LAB/proj.origin.git"; git -C "$PROJ" fetch -q origin
ID=labwrap2
mkdir -p "$LAB/data/$ID"
cat > "$LAB/data/$ID/brief.md" <<EOF
# Task
## Captain's intent
Lab proof of the launch-wrap seam. Do nothing; wait.

## Firstmate spec
Do nothing.

# Definition of done
Delivery contract: mode=local-only
EOF
echo "--- start lab tmux server and run fm-spawn.sh inside it"
export TMUX_TMPDIR="$LAB/tmux"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
  TREEHOUSE_ROOT="$LAB/treehouse" \
  tmux -L fm-lab new-session -d -s firstmate -x 200 -y 50 -c "$WT" -e FM_HOME="$LAB" -e TREEHOUSE_ROOT="$LAB/treehouse" \
  "bash -c 'FM_SPAWN_NO_GUARD=1 \"$WT/bin/fm-spawn.sh\" $ID \"$PROJ\" --mode local-only --yolo off > \"$LAB/spawn.out\" 2>&1; echo rc=\$? >> \"$LAB/spawn.out\"; sleep 600'"
for i in $(seq 1 180); do grep -q '^rc=' "$LAB/spawn.out" 2>/dev/null && break; sleep 1; done
echo "--- spawn output"; cat "$LAB/spawn.out"
sleep 8
echo "--- lab tmux windows/panes"
tmux -L fm-lab list-panes -a -F '#{window_name} cmd=#{pane_current_command} path=#{pane_current_path}'
echo "--- wrapper marker (written by the extension wrapper when the pane launched)"
cat "$LAB/wrap-marker" 2>/dev/null || echo "NO MARKER"
echo "--- process tree of the wrapped pane"
for p in $(tmux -L fm-lab list-panes -a -F '#{window_name} #{pane_pid}' | awk '$1 ~ /labwrap2/ {print $2}'); do ps -o pid,ppid,command -g "$(ps -o pgid= -p $p | tr -d ' ')" 2>/dev/null | cut -c1-220; done
echo "--- crewmate pane capture"
W=$(tmux -L fm-lab list-windows -a -F '#{session_name}:#{window_name}' | grep labwrap2 | head -1)
[ -n "$W" ] && tmux -L fm-lab capture-pane -p -t "$W" | tail -30
echo "--- task state after refusal"; ls "$LAB/state" | grep labwrap2 || echo "no labwrap2 state files"; ls "$LAB/treehouse" -R 2>/dev/null | head -3; echo "--- teardown"
tmux -L fm-lab kill-server 2>/dev/null
sleep 1
(cd "$PROJ" && TREEHOUSE_ROOT="$LAB/treehouse" treehouse return --force "$(ls -d "$LAB"/treehouse/*/*/proj 2>/dev/null | head -1)" >/dev/null 2>&1) || true
echo "$LAB" > "$E/.lastlab"
