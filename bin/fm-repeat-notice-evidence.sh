#!/usr/bin/env bash
# fm-repeat-notice-evidence.sh - the owner of the pre-decision evidence
# snapshot recorded beside a supervision outcome for prospective
# repeat-notification analysis (bin/fm-branch-outcome.sh owns the row format).
#
# Usage:
#   fm-repeat-notice-evidence.sh snapshot <task-id>
#     Print exactly one compact JSON object on one line:
#       {"active_pid_set_hash":<hex|null>,"pr_head_sha":<hex|null>,"wait_expiry_epoch":<int|null>}
#     and exit 0 for every input. Collection is best-effort, local-only, and
#     never touches the network, the wake queue, or any record; any value that
#     cannot be established from local records is JSON null.
#
# The supervision host and the Pi branch call it when a wake is accepted, before
# the branch decides anything, and carry the line to the outcome append, so the
# row describes the state at decision time rather than append time.
#
# Fields (each read once, from its existing owner, never inferred):
#   active_pid_set_hash  sha256 over the sorted, de-duplicated "pid<TAB>identity"
#     lines of every process whose cwd is under the task's own worktree or
#     tasktmp (bin/fm-task-process-lib.sh, the discovery teardown reaps with).
#     Order- and duplicate-independent. The hash of the empty input is a genuine
#     observed-empty set; null means the scan was unavailable (no lsof, no local
#     task directory, a failed scan, or a process alive whose identity could not
#     be read). Raw pids and identities are never printed or stored.
#   pr_head_sha  the task meta's recorded pr_head=, only when it is a full
#     lowercase hex object id; never resolved from a remote.
#   wait_expiry_epoch  the epoch of the "until <UTC time>" on the task's latest
#     status line when that line is a declared paused wait
#     (bin/fm-classify-lib.sh status_paused_until); never inferred.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"

emit() { # <hash|""> <head|""> <expiry|"">
  local h=null p=null w=null
  [ -z "$1" ] || h="\"$1\""
  [ -z "$2" ] || p="\"$2\""
  [ -z "$3" ] || w=$3
  printf '{"active_pid_set_hash":%s,"pr_head_sha":%s,"wait_expiry_epoch":%s}\n' "$h" "$p" "$w"
}

[ "${1:-}" = snapshot ] && [ "$#" -eq 2 ] || { echo "usage: fm-repeat-notice-evidence.sh snapshot <task-id>" >&2; exit 2; }
TASK=$2
case "$TASK" in ''|*[!A-Za-z0-9._-]*) emit '' '' ''; exit 0 ;; esac

collect() {
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  # shellcheck source=bin/fm-pr-lib.sh
  . "$SCRIPT_DIR/fm-pr-lib.sh" || return 1
  # shellcheck source=bin/fm-nm-run-lib.sh
  . "$SCRIPT_DIR/fm-nm-run-lib.sh" || return 1
  # shellcheck source=bin/fm-task-process-lib.sh
  . "$SCRIPT_DIR/fm-task-process-lib.sh" || return 1

  local meta="$STATE/$TASK.meta" status="$STATE/$TASK.status"
  local hash='' head='' expiry='' line kind wt tmp
  if [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ]; then
    head=$(grep '^pr_head=' "$meta" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    fm_pr_head_valid "$head" || head=''
    kind=$(grep '^kind=' "$meta" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    wt=$(grep '^worktree=' "$meta" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    tmp=$(grep '^tasktmp=' "$meta" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    if [ "$kind" != secondmate ]; then hash=$(pid_set_hash "$wt" "$tmp" || true); fi
  fi
  if [ -f "$status" ] && [ -r "$status" ] && [ ! -L "$status" ]; then
    line=$(tail -n 1 "$status" 2>/dev/null || true)
    if [ -n "$line" ]; then
      expiry=$(status_paused_until "$line" 2>/dev/null || true)
      case "$expiry" in ''|*[!0-9]*) expiry='' ;; esac
    fi
  fi
  emit "$hash" "$head" "$expiry"
}

pid_set_hash() { # <worktree> <tasktmp> -> hex on stdout, or failure when unavailable
  local dir real=0 roots=() pid ident lines='' sum
  command -v lsof >/dev/null 2>&1 || return 1
  for dir in "$1" "$2"; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    real=$((real + 1))
    roots+=("$dir")
  done
  [ "$real" -gt 0 ] || return 1
  task_pids_under_roots "${roots[@]}" || return 1
  for pid in $TASK_PIDS; do
    if ident=$(task_process_identity "$pid"); then
      lines="$lines$pid	$ident
"
    elif kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
  done
  sum=$(printf '%s' "$lines" | LC_ALL=C sort -u | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null; } | cut -d' ' -f1) || return 1
  case "$sum" in *[!0-9a-f]*|'') return 1 ;; esac
  [ "${#sum}" -eq 64 ] || return 1
  printf '%s' "$sum"
}

out=$(collect 2>/dev/null) || out=''
case "$out" in
  '{"active_pid_set_hash":'*) printf '%s\n' "$out" | head -n 1 ;;
  *) emit '' '' '' ;;
esac
exit 0
