#!/usr/bin/env bash
# fm-capacity-release.sh - free a verified-inactive task's place in its
# project's declared capacity without giving up the task, and take the place
# back before anything resumes it.
#
# Usage:
#   fm-capacity-release.sh release <task-id>
#   fm-capacity-release.sh reacquire <task-id> [--wait <secs>]
#   fm-capacity-release.sh list
#
# A task owns its record, worktree, branch, brief, status log, open decisions,
# and backlog item; a place in config/project-capacity is only the right to
# execute on the project's machine-local resource. A worker that has stopped and
# can only be started again by Firstmate need not keep the place while it waits.
# bin/fm-project-capacity-lib.sh owns the release record, the count-time proof
# that keeps it valid, and admission; this script owns which waits can be
# released and the command surface.
#
# release judges the task from current evidence and accepts no verdict as input.
# It frees the place only when ALL of these hold:
#   - the task is a local ship or scout of this home, with no recorded ready PR
#     (pr= already frees its place) and with its project and worktree present;
#   - the newest status line is done:, needs-decision:, or blocked:, the waits
#     whose brief tells the worker to stop and end its turn until Firstmate
#     answers through bin/fm-send.sh or a relaunch;
#   - bin/fm-crew-state.sh (forge reads off) reads done, blocked, or parked from
#     the status log or the pane, never from a no-mistakes run: any run it
#     attributes to the task - executing, monitoring CI, or held at a gate -
#     is validation in progress and keeps its place;
#   - the agent reads idle (bin/fm-busy-lib.sh), and the steering inbox holds
#     no unhandled message.
# It takes the task's lifecycle lock (the one bin/fm-control.sh holds) and the
# inbox delivery lock (the one bin/fm-send.sh holds from its capacity check
# through delivery on every plane: inbox records, keys, and typed text), re-checks
# that the status log is unchanged since it was judged, the inbox is still
# empty, and the agent still idle, and only then writes the release record.
# Nothing else changes: no agent is stopped, no file in the worktree or task
# record is touched, and no status line is appended.
#
# Waits that stay counted, and why safe exclusion cannot be proven for them:
#   - paused: lines, including attended setup waits: the brief tells a paused
#     worker to resume by itself when its condition clears, so no gate stands
#     between the wait and renewed execution;
#   - paused [wait=job]: the worker's own job is running;
#   - any no-mistakes run attributed to the task, including a ci step waiting
#     on remote checks: the pipeline acts on its own (CI fix rounds, rebases)
#     without the worker or Firstmate, and a held gate resumes on a respond;
#   - working, failed, unknown, or unreadable state, and a busy or unreadable
#     agent: inactivity is not proven.
# Refusal exits 3, prints one `refused:` line, and changes nothing.
#
# reacquire takes the place back (fm_project_capacity_reacquire): under the
# shared project lock, waiting up to --wait seconds (default 60) for it, it
# counts the other holders and removes the release record only when a place is
# free. It exits 0 when the task holds its place (also when it was never
# released), 75 with one `deferred:` line when the project is full or its lock
# stayed busy (the release record stays and the task stays released), and 1 on
# an unreadable declaration or holder count. bin/fm-send.sh runs it before
# delivering anything to a released task, and bin/fm-control.sh relaunch and
# bin/fm-spawn.sh --relaunch run it before replacing the agent, so no resume
# path executes on the project without a place.
#
# list prints one line per release record in this home: `<id> released
# <epoch>` while it still frees the place, or `<id> counted <epoch>: <why>`
# once its proof no longer holds and the task is counted again.
#
# bin/fm-teardown.sh removes the record with the task. Exit 2 is a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

# The crew-state owner; the override exists for tests.
CREW_STATE_BIN="${FM_CAPACITY_RELEASE_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
CREW_STATE_SECS=${FM_CAPACITY_RELEASE_CREW_STATE_SECS:-120}
case "$CREW_STATE_SECS" in ''|*[!0-9]*|0) CREW_STATE_SECS=120 ;; esac

usage() { sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"; }
die() { printf 'fm-capacity-release: %s\n' "$1" >&2; exit "${2:-1}"; }

LOCKS_HELD=
cleanup() {
  local lock
  for lock in $LOCKS_HELD; do fm_lock_release "$lock" || true; done
  LOCKS_HELD=
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

refuse() {  # <id> <why>
  printf 'refused: %s keeps its place: %s\n' "$1" "$2"
  exit 3
}

valid_id() { [ -n "$1" ] && fm_task_id_creation_valid "$1"; }

# The newest status line's verb, or empty.
last_verb() {  # <status-file>
  local line='' last='' verb
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "${line//[[:space:]]/}" ] || last=$line
  done < "$1"
  status_line_verb "$last" verb
  printf '%s' "$verb"
}

agent_idle() {  # <id>
  local verdict
  verdict=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in
    idle\ *) return 0 ;;
    *) printf '%s' "${verdict:-unknown}"; return 1 ;;
  esac
}

cmd_release() {
  local id=${1-} meta kind project wt sum verb crew crew_state crew_source why
  local inbox_lock control_lock tree gen tmp rec
  valid_id "$id" || die "usage: fm-capacity-release.sh release <task-id>" 2
  meta="$STATE/$id.meta"
  [ -f "$meta" ] || die "no task '$id' in $STATE"
  rec=$(fm_project_capacity_release_path "$STATE" "$id")
  if fm_project_capacity_release_holds "$STATE" "$id" "$meta"; then
    printf 'released %s: already released; its place stays free\n' "$id"
    return 0
  fi
  kind=$(fm_meta_get "$meta" kind)
  case "${kind:-ship}" in
    ship|scout) ;;
    *) refuse "$id" "a $kind is not a worker that holds a project place" ;;
  esac
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || refuse "$id" "it runs on another machine"
  [ -z "$(fm_meta_get "$meta" pr)" ] || refuse "$id" "its ready PR is recorded, so it already holds no place"
  project=$(fm_meta_get "$meta" project)
  [ -n "$project" ] && [ -d "$project" ] || refuse "$id" "its project directory is missing"
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || refuse "$id" "its worktree is missing"

  [ -f "$STATE/$id.status" ] || refuse "$id" "it has no status log to prove its wait"
  sum=$(fm_project_capacity_status_sum "$STATE/$id.status") || refuse "$id" "its status log cannot be read"
  verb=$(last_verb "$STATE/$id.status")
  case "$verb" in
    done|needs-decision|blocked) ;;
    paused) refuse "$id" "a paused worker resumes by itself when its wait clears, so no gate stands before it executes again" ;;
    *) refuse "$id" "its newest status line (${verb:-none}) is not a stopped wait" ;;
  esac
  fm_project_capacity_inbox_pending "$STATE" "$id" && refuse "$id" "an instruction is waiting in its steering inbox"
  why=$(agent_idle "$id") || refuse "$id" "its agent is not proven idle ($why)"

  crew=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG FM_CREW_STATE_NO_FORGE=1 \
    fm_run_timed "$CREW_STATE_SECS" "$CREW_STATE_BIN" "$id" 2>/dev/null </dev/null) || crew=
  crew=${crew%%$'\n'*}
  crew_state=${crew#state: }
  crew_state=${crew_state%% *}
  crew_source=${crew#* · source: }
  crew_source=${crew_source%% *}
  case "$crew" in state:\ *\ ·\ source:\ *) ;; *) refuse "$id" "its current state cannot be read" ;; esac
  case "$crew_source" in
    run-step) refuse "$id" "a no-mistakes run is attributed to it ($crew_state), so validation is still in progress" ;;
    status-log|pane) ;;
    *) refuse "$id" "its current state comes from $crew_source, not a stopped worker" ;;
  esac
  case "$crew_state" in
    done|blocked|parked) ;;
    *) refuse "$id" "its current state reads $crew_state" ;;
  esac

  control_lock="$STATE/.control-$id.lock"
  fm_lock_try_acquire "$control_lock" || refuse "$id" "another lifecycle action is running for it"
  LOCKS_HELD="$LOCKS_HELD $control_lock"
  inbox_lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$inbox_lock" || refuse "$id" "its inbox delivery lock could not be acquired"
  LOCKS_HELD="$LOCKS_HELD $inbox_lock"
  # fm-send enqueues under the inbox lock and fm-control relaunches under the
  # lifecycle lock, so the evidence re-read here cannot go stale before the
  # record is written.
  [ "$(fm_project_capacity_status_sum "$STATE/$id.status" 2>/dev/null)" = "$sum" ] ||
    refuse "$id" "its status log changed while it was being judged"
  fm_project_capacity_inbox_pending "$STATE" "$id" && refuse "$id" "an instruction arrived in its steering inbox"
  why=$(agent_idle "$id") || refuse "$id" "its agent is no longer idle ($why)"
  tree=$(fm_project_capacity_tree_print "$wt" 2>/dev/null) || refuse "$id" "its worktree cannot be read"
  gen=$(fm_meta_get "$meta" spawn_gen)

  tmp=$(mktemp "$STATE/.capacity-release.XXXXXX") || die "cannot write in $STATE"
  if ! { chmod 600 "$tmp" &&
    printf 'released_at=%s\nspawn_gen=%s\nworktree=%s\nstatus=%s\ntree=%s\nevidence=%s\n' \
      "$(date +%s)" "$gen" "$wt" "$sum" "$tree" "$crew" > "$tmp" &&
    mv -f -- "$tmp" "$rec"; }; then
    rm -f -- "$tmp"
    die "the release record for $id could not be written"
  fi
  printf 'released %s: its place on %s is free while it waits; its record, worktree, branch, and open decisions are unchanged, and any resume takes the place back first\n' \
    "$id" "$(basename "$project")"
}

cmd_reacquire() {
  local id=${1-} wait=60 rc=0
  valid_id "$id" || die "usage: fm-capacity-release.sh reacquire <task-id> [--wait <secs>]" 2
  shift
  if [ "$#" -gt 0 ]; then
    [ "$1" = --wait ] && [ "$#" -eq 2 ] || die "usage: fm-capacity-release.sh reacquire <task-id> [--wait <secs>]" 2
    case "$2" in ''|*[!0-9]*) die "--wait takes whole seconds" 2 ;; esac
    wait=$2
  fi
  fm_project_capacity_reacquire "$FM_HOME" "$CONFIG" "$STATE" "$id" "$wait" || rc=$?
  case "$rc" in
    0) return 0 ;;
    "$FM_PROJECT_CAPACITY_DEFER_EXIT")
      printf 'deferred: %s stays released and was not resumed: %s; resume it once a place frees\n' \
        "$id" "$FM_PROJECT_CAPACITY_ERROR" >&2
      exit "$rc"
      ;;
    *) die "could not take back $id's place: ${FM_PROJECT_CAPACITY_ERROR:-unknown error}" ;;
  esac
}

cmd_list() {
  local rec id at
  for rec in "$STATE"/*.capacity-release; do
    [ -f "$rec" ] || continue
    id=$(basename "$rec" .capacity-release)
    at=$(fm_meta_get "$rec" released_at)
    if fm_project_capacity_release_holds "$STATE" "$id" "$STATE/$id.meta"; then
      printf '%s released %s\n' "$id" "${at:-?}"
    else
      printf '%s counted %s: %s\n' "$id" "${at:-?}" "${FM_PROJECT_CAPACITY_RELEASE_WHY:-its task record is gone}"
    fi
  done
}

case "${1-}" in
  release) shift; [ "$#" -eq 1 ] || die "usage: fm-capacity-release.sh release <task-id>" 2; cmd_release "$1" ;;
  reacquire) shift; cmd_reacquire "$@" ;;
  list) shift; [ "$#" -eq 0 ] || die "usage: fm-capacity-release.sh list" 2; cmd_list ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
