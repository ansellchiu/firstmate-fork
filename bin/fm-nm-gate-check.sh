#!/usr/bin/env bash
# fm-nm-gate-check.sh - read-only drift check for a no-mistakes gate.
#
# Usage: fm-nm-gate-check.sh <clone-path>
#        fm-nm-gate-check.sh --all
#
# A no-mistakes gate is a bare repository the pipeline pushes through. no-mistakes
# creates it once, with a plain `git init --bare` (so always the SHA-1 object
# format), and `no-mistakes init` never repairs an existing gate. A gate can
# therefore record an older posture than its clone has now, and the pipeline's
# push step then fails or misroutes after a worker has already spent a run.
# This check reports each such mismatch, one line per mismatch on stdout, and
# exits 1 if any is found (0 when the gate agrees, 2 on a usage error).
#
# Checked, for the clone's `no-mistakes` remote resolved to its gate directory:
#   - object format: the clone's vs the gate's `git rev-parse --show-object-format`
#   - origin: gate, clone and available registry upstream_url, normalised across
#     SSH/HTTPS URL forms (host case-folded; owner/repo case-folded only on
#     github.com, where case is not part of repository identity); GitHub rename
#     redirects via gh-axi when available (offline/unavailable redirect checks
#     are reported on stderr, not failures)
#   - managed hooks: the gate's hooks/pre-receive and hooks/post-receive exist
#   - the remote points at a path that exists
# A clone with no `no-mistakes` remote is out of scope: nothing printed, exit 0.
# Every mismatch line names its remedy. This script never applies one: it only
# reads, and a remedy that replaces a gate is the operator's or firstmate's call.
#
# --all walks the repos table of the no-mistakes state database read-only, in
# one home resolved for the current directory (NM_HOME or the configured resolver).
# It does not enumerate other homes. Homes sharing that database share this
# inventory. The state-database path is printed first, then a line for every registered
# repo: `ok <path>`, the path-prefixed mismatch lines, or `skipped <path>: clone
# missing`, `skipped <path>: not a git repo`, or `skipped <path>: no gate remote`
# (never `ok` for a repo that was not checked). A skip is not a mismatch. It
# exits 1 when any repo mismatches and 2 on a database read error.
# No remedy changes a repo's history or delivery mode.
set -u

# shellcheck source=bin/fm-nm-run-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-nm-run-lib.sh"

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

fm_nm_gate_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

fm_nm_gate_strip_url() {
  local url=$1 host='' path
  case "$url" in
  https://* | ssh://*)
    url=${url#*://}
    host=${url%%/*}
    path=${url#*/}
    host=${host##*@}
    host=${host%%:*}
    ;;
  *@*:*)
    host=${url%%:*}
    host=${host##*@}
    path=${url#*:}
    ;;
  esac
  if [ -n "$host" ]; then
    host=$(fm_nm_gate_lower "$host")
    [ "$host" != github.com ] || path=$(fm_nm_gate_lower "$path")
    url="$host/$path"
  fi
  url=${url%/}
  url=${url%.git}
  printf '%s\n' "$url"
}

# fm_nm_gate_sql <db> <query>
# Read-only query. A WAL-mode database left without its -wal/-shm sidecars (as
# no-mistakes leaves it on exit) must not be opened with -readonly: depending on
# the SQLite build that either fails or recreates the sidecars on disk. With no
# -wal file the main database is complete, so read it as an immutable (still
# read-only) URI, which never touches the sidecars.
fm_nm_gate_sql() {
  local db=$1 sql=$2 uri
  if [ ! -f "$db" ] || [ -e "$db-wal" ]; then
    sqlite3 -readonly "$db" "$sql"
    return
  fi
  uri=${db//%/%25}
  uri=${uri//\?/%3f}
  uri=${uri//#/%23}
  sqlite3 -readonly "file:$uri?immutable=1" "$sql"
}

# fm_nm_gate_runs_note <gate-dir> <clone-path>
# Prints a sentence about recorded runs when the state database lists any for the
# gate; empty when none or when the database is unreadable.
fm_nm_gate_runs_note() {
  local gate=$1 clone=$2 db repo_id count
  db=$(fm_nm_state_db "$clone")
  [ -f "$db" ] && command -v sqlite3 >/dev/null 2>&1 || return 0
  repo_id=$(basename "$gate")
  repo_id=${repo_id%.git}
  case "$repo_id" in
  *[!A-Za-z0-9_-]* | '') return 0 ;;
  esac
  count=$(fm_nm_gate_sql "$db" "SELECT count(*) FROM runs WHERE repo_id = '$repo_id'" 2>/dev/null) || return 0
  case "$count" in
  '' | 0 | *[!0-9]*) return 0 ;;
  esac
  printf ' The gate has %s recorded run(s): get the supervisor'"'"'s approval before replacing it.' "$count"
}

# fm_nm_gate_check_clone <clone-path> <line-prefix>
# Prints one line per mismatch; returns 1 when any was printed.
fm_nm_gate_check_clone() {
  local clone=$1 prefix=$2 gate_url gate clone_fmt gate_fmt clone_origin gate_origin found=0 hook runs_note
  local db registry_origin='' clone_name gate_name registry_name name host repo resolved seen=''
  git -C "$clone" rev-parse --git-dir >/dev/null 2>&1 || return 0
  gate_url=$(git -C "$clone" remote get-url no-mistakes 2>/dev/null) || return 0
  [ -n "$gate_url" ] || return 0
  gate=${gate_url#file://}
  case "$gate" in /*) ;; *) gate="$clone/$gate" ;; esac
  if [ ! -d "$gate" ]; then
    printf '%sno-mistakes gate missing: remote no-mistakes points at %s, which does not exist; remedy: run "no-mistakes init" in %s to recreate the gate, or remove the stale remote with "git -C %s remote remove no-mistakes" first.\n' \
      "$prefix" "$gate_url" "$clone" "$clone"
    return 1
  fi
  clone_fmt=$(git -C "$clone" rev-parse --show-object-format 2>/dev/null) || clone_fmt=
  gate_fmt=$(git --git-dir="$gate" rev-parse --show-object-format 2>/dev/null) || gate_fmt=
  if [ -n "$clone_fmt" ] && [ "$clone_fmt" != "$gate_fmt" ]; then
    runs_note=$(fm_nm_gate_runs_note "$gate" "$clone")
    printf '%sno-mistakes gate object-format mismatch: clone is %s but gate %s is %s, so the gate push fails with "receiving end does not support this repository'"'"'s hash algorithm"; remedy: move the gate aside, "git init --bare --object-format=%s %s", then run "no-mistakes init" in %s (its bare-repo step is a no-op on an existing gate).%s\n' \
      "$prefix" "$clone_fmt" "$gate" "${gate_fmt:-unreadable}" "$clone_fmt" "$gate" "$clone" "$runs_note"
    found=1
  fi
  clone_origin=$(git -C "$clone" remote get-url origin 2>/dev/null) || clone_origin=
  gate_origin=$(git --git-dir="$gate" remote get-url origin 2>/dev/null) || gate_origin=
  db=$(fm_nm_state_db "$clone")
  if [ -f "$db" ] && command -v sqlite3 >/dev/null 2>&1; then
    registry_origin=$(fm_nm_gate_sql "$db" "SELECT upstream_url FROM repos WHERE working_path = '${clone//\'/\'\'}'" 2>/dev/null) || registry_origin=
  fi
  clone_name=$(fm_nm_gate_strip_url "$clone_origin")
  gate_name=$(fm_nm_gate_strip_url "$gate_origin")
  registry_name=$(fm_nm_gate_strip_url "$registry_origin")
  if [ "$clone_name" != "$gate_name" ] || { [ -n "$registry_name" ] && [ "$clone_name" != "$registry_name" ]; }; then
    printf '%sno-mistakes gate origin mismatch: clone=%s gate=%s registry=%s; remedy: verify the intended upstream, then "git --git-dir=%s remote set-url origin %s" and run "no-mistakes init" in %s to refresh registration.\n' \
      "$prefix" "${clone_origin:-unset}" "${gate_origin:-unset}" "${registry_origin:-unavailable}" "$gate" "$clone_origin" "$clone"
    found=1
  fi
  for name in "$clone_name" "$gate_name" "$registry_name"; do
    [ -n "$name" ] || continue
    case "|$seen|" in *"|$name|"*) continue ;; esac
    seen="${seen:+$seen|}$name"
    host=${name%%/*}
    repo=${name#*/}
    # Only normalised host/owner/repo names are GitHub API candidates.
    case "$host" in *.*) ;; *) continue ;; esac
    case "$repo" in */*) ;; *) continue ;; esac
    if command -v gh >/dev/null 2>&1 && command -v gh-axi >/dev/null 2>&1 &&
      resolved=$(fm_nm_bounded "$clone" 10 gh-axi api "repos/$repo" --hostname "$host" --jq .full_name 2>/dev/null) &&
      [ -n "$resolved" ]; then
      if [ "$(fm_nm_gate_lower "$resolved")" != "$(fm_nm_gate_lower "$repo")" ]; then
        printf '%sno-mistakes origin rename mismatch: %s resolves to %s/%s; remedy: update clone and gate origins to the canonical repository and run "no-mistakes init" in %s to refresh registration.\n' \
          "$prefix" "$name" "$host" "$resolved" "$clone"
        found=1
      fi
    else
      printf '%srename redirect check skipped: %s (GitHub CLI unavailable or offline).\n' "$prefix" "$name" >&2
    fi
  done
  for hook in pre-receive post-receive; do
    if [ ! -e "$gate/hooks/$hook" ]; then
      printf '%sno-mistakes gate missing managed hook: %s/hooks/%s does not exist, so pushes bypass the pipeline; remedy: run "no-mistakes init" in %s to reinstall the managed hooks.\n' \
        "$prefix" "$gate" "$hook" "$clone"
      found=1
    fi
  done
  return "$found"
}

fm_nm_gate_check_all() {
  local db working_path paths out rc=0
  db=$(fm_nm_state_db "$PWD")
  printf 'state database: %s\n' "$db"
  command -v sqlite3 >/dev/null 2>&1 || {
    echo "error: --all needs sqlite3" >&2
    return 2
  }
  if ! paths=$(fm_nm_gate_sql "$db" 'SELECT working_path FROM repos ORDER BY working_path'); then
    printf 'error: cannot read registered repos from %s\n' "$db" >&2
    return 2
  fi
  while IFS= read -r working_path; do
    [ -n "$working_path" ] || continue
    if [ ! -d "$working_path" ]; then
      printf 'skipped %s: clone missing\n' "$working_path"
      continue
    fi
    if ! git -C "$working_path" rev-parse --git-dir >/dev/null 2>&1; then
      printf 'skipped %s: not a git repo\n' "$working_path"
      continue
    fi
    if [ -z "$(git -C "$working_path" remote get-url no-mistakes 2>/dev/null)" ]; then
      printf 'skipped %s: no gate remote\n' "$working_path"
      continue
    fi
    if out=$(fm_nm_gate_check_clone "$working_path" "$working_path: "); then
      printf 'ok %s\n' "$working_path"
    else
      printf '%s\n' "$out"
      rc=1
    fi
  done <<< "$paths"
  return "$rc"
}

main() {
  case "${1:-}" in
  -h | --help)
    usage
    return 0
    ;;
  --all)
    [ "$#" -eq 1 ] || {
      usage >&2
      return 2
    }
    fm_nm_gate_check_all
    return
    ;;
  '' | -*)
    usage >&2
    return 2
    ;;
  esac
  [ "$#" -eq 1 ] || {
    usage >&2
    return 2
  }
  [ -d "$1" ] || {
    echo "error: clone path is not a directory: $1" >&2
    return 2
  }
  fm_nm_gate_check_clone "$1" ''
}

# A sourced copy exposes the functions without running; an executed copy runs.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
