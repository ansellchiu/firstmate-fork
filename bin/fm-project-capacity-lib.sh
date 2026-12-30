#!/usr/bin/env bash
# fm-project-capacity-lib.sh - how many workers a project admits at once on this
# machine, and whether a fresh worker spawn still fits.
#
# A project can depend on a machine-local resource that only a few workers can
# use at the same time: a heavy test suite, a local editor stack, a device.
# Firstmate cannot see which part of a worker's life touches that resource, so
# the captain declares how many workers the project admits on this machine, and
# bin/fm-spawn.sh defers a fresh worker beyond that number instead of launching
# it only to spend full-context turns retrying the resource. A deferred task
# keeps its queued backlog item and is dispatched again when a place frees.
# Without a declaration nothing changes and dispatch stays uncapped
# (AGENTS.md section 7).
#
# This file is the single owner of the declaration format, of what holds a
# place, and of the admission verdict. docs/configuration.md "Project capacity"
# is the operator reference, and bin/fm-spawn.sh owns where the check runs.
#
# Declaration: config/project-capacity in the local root Firstmate home (the home
# bin/fm-wake-lib.sh's fm_firstmate_root_home resolves), so every home on this
# machine reads the same number for the same machine's resources. One line per
# project:
#   <project-name> <capacity>
# <project-name> is the project's registered name, which is the basename of its
# clone directory, and <capacity> is a positive integer of at most six digits.
# The capacity is the last whitespace-separated field, so the name before it may
# contain spaces. Blank lines are ignored. A line is a comment when it is `#`,
# when `#` is followed by whitespace, or when it starts with `#` and its last
# field is not an integer. A project whose name begins with `#` is declared by
# writing that `#` immediately against the rest of the name and ending the line
# with the capacity, for example `#repo 2`. A name that is `#`, or that begins
# with `#` followed by a space, is the same spelling as a comment and cannot be
# declared. Any other shape, a project named twice, or an unreadable file makes
# the whole declaration unreadable, and bin/fm-spawn.sh then refuses every fresh
# ship or scout spawn from this machine's homes rather than guessing which limit
# was meant.
#
# Occupancy: a place is held by every task record, in any local Firstmate home on
# this machine (fm_local_firstmate_state_dirs in bin/fm-wake-lib.sh), that
#   - is not a secondmate, which is a persistent home rather than a worker,
#   - names the same project identity, meaning its project resolves to the same
#     shared project lock path (fm_treehouse_project_lock_path), which is keyed
#     by the project's resolved origin, so workers in any clone of that origin
#     are counted, and
#   - has no recorded PR handoff: the pr= line bin/fm-pr-check.sh records when a
#     worker's PR is ready, after which the worker waits on review or merge and
#     no longer uses local resources, and
#   - has no capacity release that still holds (Released assignments below).
# A place therefore frees when a PR-based ship records its ready PR, when its
# release holds, or when any task is cleaned up and its record removed. A
# local-only ship and a scout have no recorded handoff and hold their place
# until cleanup unless released. A worker that is
# steered back into work after its PR handoff is not counted again.
# The declaration is matched by the spawning clone's directory name, so clones
# of one origin share the cap only when they use that same directory name. A
# clone of that origin under a different directory name finds no declaration
# and is not capped, though its workers still count as holders for a
# same-origin clone that is capped.
# A record whose project directory no longer exists cannot be matched and holds
# no place. Remote homes are never walked, because their workers run on another
# machine.
#
# Released assignments: task ownership and an execution place are separate. A
# task keeps its record, worktree, branch, brief, status log, open decisions,
# and backlog item whatever happens to its place; only execution holds a place.
# bin/fm-capacity-release.sh release frees the place of a worker it proves
# inactive and writes state/<id>.capacity-release beside the task record, and
# every resume path takes the place back first (fm_project_capacity_reacquire).
# The record is key=value lines, mode 0600, published by rename:
#   released_at  epoch second of the release
#   spawn_gen    the task record's spawn_gen at release (the running agent)
#   worktree     the task record's worktree at release
#   status       cksum of the whole status log at release
#   tree         fm_project_capacity_tree_print of the worktree at release
#   evidence     the bin/fm-crew-state.sh line the release was judged on
# A stored verdict is never trusted on its own: every count re-proves it
# (fm_project_capacity_release_holds), and the record frees the place only while
# the agent is the same one (spawn_gen), its status log has gained no line, its
# steering inbox holds no unhandled message, and its worktree's HEAD, branch,
# and working-tree content are unchanged. Anything that changes, or cannot be
# read, makes the task hold its place again without any further step, so a
# worker that resumed by some path the gates below do not cover - a captain
# typing into its window - is counted again as soon as it reports, edits, or
# commits. Releasing lowers the count and needs no project lock; reacquiring
# raises it and is admitted under the same shared project lock as a fresh
# spawn, so a resume and a spawn can never both take the last place.
# bin/fm-capacity-release.sh owns which waits can be released and why the
# others stay counted.
#
# Race safety: bin/fm-spawn.sh evaluates admission while holding the shared
# project lock and keeps holding it until the new task record is published, so
# two concurrent spawns for one project can never both publish from the same
# count. A spawn on an uncapped project can still publish a holder for a capped
# same-origin clone, so every backend takes that lock whenever the declaration
# caps any project; Orca, which otherwise never takes it, is included. Freeing a
# place needs no lock, because removing a record or adding pr= only ever lowers
# the count.
#
# Requires bin/fm-wake-lib.sh (root home, local homes, project lock, locks),
# bin/fm-secondmate-registry-lib.sh (which the local-homes walk reads), and
# bin/fm-backend.sh (fm_meta_get) to be sourced first. No side effects on source.

# Exit status of a spawn deferred because the project is at capacity: the
# sysexits "temporary failure" code, so a caller can tell a deferral that leaves
# the task queued from an ordinary failure.
# shellcheck disable=SC2034 # read by bin/fm-spawn.sh after sourcing.
FM_PROJECT_CAPACITY_DEFER_EXIT=75

# The config directory holding this machine's declaration: the spawning home's
# own <config-dir> when that home is the local root (so an override of it
# applies), otherwise the root home's config/.
fm_project_capacity_config_dir() {  # <spawning-home> <spawning-config-dir>
  local home=$1 config=$2 root home_real
  root=$(fm_firstmate_root_home "$home") || return 1
  home_real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  if [ "$root" = "$home_real" ]; then
    printf '%s\n' "$config"
  else
    printf '%s/config\n' "$root"
  fi
}

# Read the declared capacity for one project.
# Sets FM_PROJECT_CAPACITY_FILE to the declaration path, FM_PROJECT_CAPACITY
# to the project's capacity, or to empty when the project declares none, and
# FM_PROJECT_CAPACITY_ANY to 1 when the declaration caps any project at all.
# Returns 1 with FM_PROJECT_CAPACITY_ERROR when the declaration is unreadable.
fm_project_capacity_lookup() {  # <config-dir> <project-name>
  local name=$2 line lineno=0 pname pcap seen='|'
  FM_PROJECT_CAPACITY_FILE="$1/project-capacity"
  FM_PROJECT_CAPACITY=
  FM_PROJECT_CAPACITY_ANY=
  FM_PROJECT_CAPACITY_ERROR=
  if [ ! -e "$FM_PROJECT_CAPACITY_FILE" ] && [ ! -L "$FM_PROJECT_CAPACITY_FILE" ]; then
    return 0
  fi
  if [ ! -f "$FM_PROJECT_CAPACITY_FILE" ] || [ ! -r "$FM_PROJECT_CAPACITY_FILE" ]; then
    FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    # '#' followed by whitespace is always a comment, including one that ends
    # with a number. A line that begins with '#' glued to the rest of a name is
    # a declaration only when its last field is an integer; any other such line
    # stays a comment, so a note does not refuse every spawn.
    case "$line" in
      '' | '#' | '#'[[:space:]]*) continue ;;
      '#'*)
        case "${line##*[[:space:]]}" in
          *[!0-9]*) continue ;;
        esac
        ;;
    esac
    # The capacity is the last field, so the name before it may hold spaces.
    pcap=${line##*[[:space:]]}
    pname=${line%"$pcap"}
    pname=${pname%"${pname##*[![:space:]]}"}
    if [ -z "$pname" ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno is not '<project-name> <capacity>'"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$pcap" in
      '' | *[!0-9]* | 0*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity that is not a positive integer"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    if [ "${#pcap}" -gt 6 ]; then
      FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno gives $pname a capacity longer than six digits"
      FM_PROJECT_CAPACITY=
      return 1
    fi
    case "$seen" in
      *"|$pname|"*)
        FM_PROJECT_CAPACITY_ERROR="$FM_PROJECT_CAPACITY_FILE line $lineno names $pname a second time"
        FM_PROJECT_CAPACITY=
        return 1
        ;;
    esac
    seen="$seen$pname|"
    [ "$pname" != "$name" ] || FM_PROJECT_CAPACITY=$pcap
  done < "$FM_PROJECT_CAPACITY_FILE"
  [ "$seen" = '|' ] || FM_PROJECT_CAPACITY_ANY=1
  return 0
}

# Count the task records holding a place in one project's capacity.
# <project-lock> is fm_treehouse_project_lock_path for the project being
# admitted, and <project-dir> is that project's own directory, which matches
# without recomputing its identity. The local homes come from
# fm_local_firstmate_state_dirs <first-state>. <own-id> is the task being
# admitted; its own record in <first-state> is the one this spawn replaces, so
# it is not counted.
# Sets FM_PROJECT_CAPACITY_OCCUPANTS to the count and
# FM_PROJECT_CAPACITY_OCCUPANT_IDS to a comma-separated list of the holders,
# each outside <first-state> qualified with its home.
# FM_PROJECT_CAPACITY_RELEASED counts this project's records skipped because
# their capacity release still holds. Returns 1 with
# FM_PROJECT_CAPACITY_ERROR when the local homes cannot be enumerated, or when
# a state directory or task record in them cannot be read, since skipping it
# could undercount the holders.
fm_project_capacity_occupants() {  # <project-lock> <project-dir> <first-state> <own-id>
  local want=$1 own=$2 first=$3 self=$4 state meta kind project lock id label i
  local -a cache_dirs cache_locks
  FM_PROJECT_CAPACITY_OCCUPANTS=0
  FM_PROJECT_CAPACITY_OCCUPANT_IDS=
  FM_PROJECT_CAPACITY_RELEASED=0
  FM_PROJECT_CAPACITY_ERROR=
  fm_local_firstmate_state_dirs "$first" || {
    FM_PROJECT_CAPACITY_ERROR=$FM_LOCAL_FIRSTMATE_ERROR
    return 1
  }
  cache_dirs=("$own")
  cache_locks=("$want")
  for state in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
    if [ -e "$state" ] && { [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; }; then
      FM_PROJECT_CAPACITY_ERROR="local Firstmate state directory $state cannot be read"
      return 1
    fi
    for meta in "$state"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      [ "$meta" != "$first/$self.meta" ] || continue
      [ -r "$meta" ] || {
        FM_PROJECT_CAPACITY_ERROR="task record $meta cannot be read"
        return 1
      }
      kind=$(fm_meta_get "$meta" kind)
      [ "$kind" != secondmate ] || continue
      [ -z "$(fm_meta_get "$meta" pr)" ] || continue
      project=$(fm_meta_get "$meta" project)
      [ -n "$project" ] || continue
      lock=
      i=0
      while [ "$i" -lt "${#cache_dirs[@]}" ]; do
        if [ "${cache_dirs[$i]}" = "$project" ]; then
          lock=${cache_locks[$i]}
          break
        fi
        i=$((i + 1))
      done
      if [ "$i" -ge "${#cache_dirs[@]}" ]; then
        lock=$(fm_treehouse_project_lock_path "$project" 2>/dev/null) || lock=
        cache_dirs+=("$project")
        cache_locks+=("$lock")
      fi
      [ -n "$lock" ] && [ "$lock" = "$want" ] || continue
      id=$(basename "$meta" .meta)
      if fm_project_capacity_release_holds "$state" "$id" "$meta"; then
        FM_PROJECT_CAPACITY_RELEASED=$((FM_PROJECT_CAPACITY_RELEASED + 1))
        continue
      fi
      label=$id
      [ "$state" = "$first" ] || label="$id in $(dirname "$state")"
      FM_PROJECT_CAPACITY_OCCUPANTS=$((FM_PROJECT_CAPACITY_OCCUPANTS + 1))
      FM_PROJECT_CAPACITY_OCCUPANT_IDS="${FM_PROJECT_CAPACITY_OCCUPANT_IDS:+$FM_PROJECT_CAPACITY_OCCUPANT_IDS, }$label"
    done
  done
  return 0
}

# --- Released assignments (contract in the header) --------------------------

fm_project_capacity_release_path() {  # <state-dir> <task-id>
  printf '%s/%s.capacity-release' "$1" "$2"
}

# The whole status log's checksum and size; fails when it cannot be read.
fm_project_capacity_status_sum() {  # <status-file>
  local out crc size
  [ -f "$1" ] && [ -r "$1" ] || return 1
  out=$(cksum < "$1") || return 1
  read -r crc size _ <<< "$out"
  [ -n "$crc" ] && [ -n "$size" ] || return 1
  printf '%s %s\n' "$crc" "$size"
}

# 0 when the steering inbox holds an unhandled message, or cannot be read.
fm_project_capacity_inbox_pending() {  # <state-dir> <task-id>
  local dir="$1/$2.inbox" f
  [ -e "$dir" ] || [ -L "$dir" ] || return 1
  [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 0
  for f in "$dir"/*.msg; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    return 0
  done
  return 1
}

# One digest of a worktree's HEAD, branch, and working-tree content: tracked
# changes against HEAD, staged or not, and the content of every untracked file
# git does not ignore. Read-only: optional index refreshes are disabled and no
# object is written. Fails when any part cannot be read.
fm_project_capacity_tree_print() {  # <worktree>
  local wt=$1
  [ -d "$wt" ] || return 1
  (
    set -o pipefail
    export GIT_OPTIONAL_LOCKS=0
    {
      git -C "$wt" rev-parse --verify -q HEAD || exit 1
      git -C "$wt" symbolic-ref -q HEAD || printf 'detached\n'
      git -C "$wt" status --porcelain=v1 -z -uall || exit 1
      git -C "$wt" diff HEAD --binary --no-ext-diff --no-textconv || exit 1
      git -C "$wt" ls-files -z -o --exclude-standard | tr '\0' '\n' |
        git -C "$wt" hash-object --no-filters --stdin-paths || exit 1
    } | git hash-object --stdin
  )
}

# 0 when <task-id>'s capacity release in <state-dir> still proves the task
# inactive, so it holds no place. Sets FM_PROJECT_CAPACITY_RELEASE_WHY to why
# it does not, or to empty when there is no release record at all.
fm_project_capacity_release_holds() {  # <state-dir> <task-id> <meta-file>
  local state=$1 id=$2 meta=$3 rec wt sum tree now
  FM_PROJECT_CAPACITY_RELEASE_WHY=
  rec=$(fm_project_capacity_release_path "$state" "$id")
  [ -e "$rec" ] || [ -L "$rec" ] || return 1
  if [ ! -f "$rec" ] || [ -L "$rec" ] || [ ! -r "$rec" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its release record cannot be read"
    return 1
  fi
  wt=$(fm_meta_get "$rec" worktree)
  sum=$(fm_meta_get "$rec" status)
  tree=$(fm_meta_get "$rec" tree)
  if [ -z "$wt" ] || [ -z "$sum" ] || [ -z "$tree" ] || [ -z "$(fm_meta_get "$rec" released_at)" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its release record is incomplete"
    return 1
  fi
  if [ -n "$(fm_meta_get "$meta" pr)" ] || [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its task record changed shape after the release"
    return 1
  fi
  if [ "$(fm_meta_get "$rec" spawn_gen)" != "$(fm_meta_get "$meta" spawn_gen)" ] ||
    [ "$wt" != "$(fm_meta_get "$meta" worktree)" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its agent or worktree was replaced after the release"
    return 1
  fi
  now=$(fm_project_capacity_status_sum "$state/$id.status") || now=
  if [ "$now" != "$sum" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its status log changed after the release"
    return 1
  fi
  if fm_project_capacity_inbox_pending "$state" "$id"; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="an instruction is waiting in its steering inbox"
    return 1
  fi
  now=$(fm_project_capacity_tree_print "$wt" 2>/dev/null) || now=
  if [ "$now" != "$tree" ]; then
    FM_PROJECT_CAPACITY_RELEASE_WHY="its worktree changed after the release, or cannot be read"
    return 1
  fi
  return 0
}

# Take a released task's place back before anything resumes it. A task with no
# release record needs nothing and returns 0. Otherwise the place is admitted
# exactly as a fresh spawn's is: under the shared project lock (waiting up to
# <wait-secs> for it), counting every other holder, and the record is removed
# only while that lock is held and a place is free. Returns 0 when the task
# holds its place again, 75 (FM_PROJECT_CAPACITY_DEFER_EXIT) when the project
# is full or its lock stayed busy, leaving the release record exactly as it
# was, and 1 on an unreadable declaration, task record, or holder count. Sets
# FM_PROJECT_CAPACITY_ERROR to the reason for any nonzero return.
fm_project_capacity_reacquire() {  # <home> <config-dir> <state-dir> <task-id> <wait-secs>
  local home=$1 config=$2 state=$3 id=$4 wait=$5 rec meta project cfg lock
  FM_PROJECT_CAPACITY_ERROR=
  rec=$(fm_project_capacity_release_path "$state" "$id")
  [ -e "$rec" ] || [ -L "$rec" ] || return 0
  meta="$state/$id.meta"
  project=$(fm_meta_get "$meta" project)
  # A record whose project is gone holds no place to take back.
  if [ -z "$project" ] || [ ! -d "$project" ]; then
    rm -f -- "$rec" || { FM_PROJECT_CAPACITY_ERROR="$rec could not be removed"; return 1; }
    return 0
  fi
  cfg=$(fm_project_capacity_config_dir "$home" "$config") || {
    FM_PROJECT_CAPACITY_ERROR="the root Firstmate home that declares project capacity could not be resolved"
    return 1
  }
  fm_project_capacity_lookup "$cfg" "$(basename "$project")" || return 1
  if [ -z "$FM_PROJECT_CAPACITY_ANY" ]; then
    rm -f -- "$rec" || { FM_PROJECT_CAPACITY_ERROR="$rec could not be removed"; return 1; }
    return 0
  fi
  lock=$(fm_treehouse_project_lock_path "$project") || {
    FM_PROJECT_CAPACITY_ERROR="the shared project lock for $project could not be resolved"
    return 1
  }
  if ! fm_lock_acquire_wait_max "$lock" "$wait"; then
    FM_PROJECT_CAPACITY_ERROR="another spawn, resume, or cleanup held the shared project lock for $(basename "$project") for $wait s"
    return "$FM_PROJECT_CAPACITY_DEFER_EXIT"
  fi
  if [ -n "$FM_PROJECT_CAPACITY" ]; then
    if ! fm_project_capacity_occupants "$lock" "$project" "$state" "$id"; then
      fm_lock_release "$lock" || true
      return 1
    fi
    if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_PROJECT_CAPACITY" ]; then
      fm_lock_release "$lock" || true
      FM_PROJECT_CAPACITY_ERROR="project $(basename "$project") admits $FM_PROJECT_CAPACITY worker(s) at once on this machine and $FM_PROJECT_CAPACITY_OCCUPANTS already hold a place ($FM_PROJECT_CAPACITY_OCCUPANT_IDS)"
      return "$FM_PROJECT_CAPACITY_DEFER_EXIT"
    fi
  fi
  if ! rm -f -- "$rec"; then
    fm_lock_release "$lock" || true
    FM_PROJECT_CAPACITY_ERROR="$rec could not be removed"
    return 1
  fi
  fm_lock_release "$lock" || true
  return 0
}
