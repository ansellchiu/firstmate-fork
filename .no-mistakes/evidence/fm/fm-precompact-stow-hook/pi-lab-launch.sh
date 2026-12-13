#!/bin/sh
# Launch a real Pi TUI on the lab socket with only the extension under test.
# $1 = window name, rest = extra env assignments
name=$1; shift
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_TASK_ID TMUX_TMPDIR="/var/folders/52/xcqf00nn5kd1k_zk6377bs340000gn/T/fm-lab.SuBhk9/tmux" \
  tmux -L fm-lab new-session -d -s "$name" -x 160 -y 48 -c "{run-worktree}" -e FM_HOME="/var/folders/52/xcqf00nn5kd1k_zk6377bs340000gn/T/fm-lab.SuBhk9" "$@" \
  pi --agent-dir "/var/folders/52/xcqf00nn5kd1k_zk6377bs340000gn/T/fm-lab.SuBhk9/pi-agent" --session-dir "/var/folders/52/xcqf00nn5kd1k_zk6377bs340000gn/T/fm-lab.SuBhk9/sessions/$name" -na --no-extensions -e "{run-worktree}/.pi/extensions/fm-primary-precompact-checkpoint.ts" --no-mcp --no-skills -nc -np --no-themes
