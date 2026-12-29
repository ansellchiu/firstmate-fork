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
#   active_pid_set_hash  always null today. No existing authoritative record
#     names a task's active process set (task metadata records no pid, and a
#     system-wide process scan is out of scope for the notification path), so
#     nothing is inferred. When a task-scoped process-identity record exists,
#     this is the one place to hash it: sha256 over the sorted, de-duplicated
#     identities, with the hash of the empty input meaning an observed empty set
#     and null meaning unavailable. Raw process data is never printed or stored.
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

  local meta="$STATE/$TASK.meta" status="$STATE/$TASK.status"
  local hash='' head='' expiry='' line
  if [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ]; then
    head=$(grep '^pr_head=' "$meta" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)
    fm_pr_head_valid "$head" || head=''
  fi
  if [ -f "$status" ] && [ -r "$status" ] && [ ! -L "$status" ]; then
    line=$(last_status_line "$status" 2>/dev/null || true)
    if [ -n "$line" ]; then
      expiry=$(status_paused_until "$line" 2>/dev/null || true)
      case "$expiry" in ''|*[!0-9]*) expiry='' ;; esac
    fi
  fi
  emit "$hash" "$head" "$expiry"
}

out=$(collect 2>/dev/null) || out=''
case "$out" in
  '{"active_pid_set_hash":'*) printf '%s\n' "$out" | head -n 1 ;;
  *) emit '' '' '' ;;
esac
exit 0
