#!/usr/bin/env bash
# fm-upstream.sh - the one owner of the public-upstream check and of the safe
# reconciliation that precedes a private-origin self-update.
#
# Firstmate here has two remotes with different jobs:
#   origin   - the PRIVATE repo. The only push and pull-request target.
#   upstream - the PUBLIC canonical Firstmate repo. FETCH ONLY, always.
# This script never pushes, never opens a pull request, and never runs a git
# command against `upstream` other than `fetch`. `bin/fm-update.sh` still owns
# the guarded fast-forward of this home and its secondmates from origin; this
# script is what runs BEFORE it, so "origin is current" is never mistaken for
# "we have everything public upstream published".
#
# Commands:
#   check                 bounded upstream fetch, then classify (default command)
#   reconcile             prepare an isolated reconciliation branch, never touching
#                         the active checkout
#   cleanup               remove a reconciliation worktree, keeping its branch
#   carried <head> <base> <upstream>
#                         count commits reachable from both <head> and <upstream>
#                         that <base> does not contain
#   pr-guard              say whether one pull request carries public upstream
#   pr-landed             say whether a carried upstream commit is on a branch
#   repair-ancestry       record a proven ancestry gap as a content-free merge
#                         on an isolated branch
#
# check classifies into exactly four answers, reported separately:
#   current      - upstream has no commit origin lacks
#   contained    - every upstream commit origin lacks is already patch-equivalent
#                  to something origin carries (`git cherry`), so replaying them
#                  would duplicate work
#   ancestry-gap - upstream through a recorded point is already in origin by
#                  content, but the landing dropped the upstream parent; repair
#                  that ancestry before reconciling
#   diverged     - at least one genuinely new upstream commit; reconciliation is owed
# A comparison that could not run at all is not one of those answers: it degrades.
#
# reconcile builds the merge in a fresh worktree on a NEW branch based on
# origin/<default>, so every private commit is preserved by construction and the
# running main branch is never moved by unmerged work. A conflict is a stop:
# the merge is aborted, the conflicting paths are reported for a semantic
# reconciliation (the /updatefirstmate skill owns who performs it), and the
# scratch branch and worktree are discarded - or, when that teardown cannot
# complete, reported as kept with the recovery it needs.
# A merge git refuses outright never started, so no semantic judgement is owed
# for it: it is reported as `reconcile: failed:` carrying git's own reason,
# under the same teardown rules. Nothing is ever forced, stashed, reset, or
# rewritten.
#
# The prepared branch then ships through Firstmate's no-mistakes delivery path
# to a pull request against origin, and that pull request must land as a merge
# commit (`merge-method-required: merge`): a squash or rebase keeps the files
# and discards the upstream parent.
# `.agents/skills/updatefirstmate/SKILL.md` owns that end-to-end workflow.
#
# bin/fm-private-divergence.sh owns the private-divergence inventory; check and
# reconcile both run it and pass its lines through, so an intentional private
# modification is distinguished from accidental drift instead of being replayed
# or dropped.
#
# Usage:
#   fm-upstream.sh [check [--review]]
#   fm-upstream.sh reconcile [--branch <name>] [--worktree <dir>]
#   fm-upstream.sh cleanup --worktree <dir>
#   fm-upstream.sh carried <head> <base> <upstream>
#   fm-upstream.sh pr-guard --repo-url <url> --pr-ref <refname> --head <full-sha> --base <branch>
#   fm-upstream.sh pr-landed --through <full-sha> --base <branch>
#   fm-upstream.sh repair-ancestry [--dry-run] [--branch <name>] [--worktree <dir>]
#
# check --review is run only inside the daily review's whole-process timeout.
# It uses the same configured remote
# and comparison, but fetches only the default branch into its remote-tracking
# ref and reports the comparison's full commit identities.
#
# carried, pr-guard, and pr-landed do their git work in a disposable bare
# repository that alternates to this repo's object store. They never fetch into
# this repo, never call the topology check, and never write under this repo or
# under state. The scratch repository is removed on exit.
#
# carried resolves every argument in that scratch repository, then prints:
#   upstream-carried-commits: <N>
#   upstream-carried-through: <full sha>
# The through line is printed only when N is greater than zero. A missing
# argument is usage. A revision that does not resolve to a commit prints
# `carried: unresolvable: <rev>` and exits 2.
#
# pr-guard decides in order, and stops at the first decision. A missing or
# empty flag, or a --head that is not a full 40- or 64-hex-character SHA, is
# usage and exits 1 before any network. A repo URL that is not this home's
# origin, or a missing upstream remote, prints
# `upstream-guard: not-applicable: <why>` with no network. No default branch, a failed fetch, or a head commit the pull-request
# ref cannot reach prints `upstream-guard: unknown: <why>`. Otherwise it prints
# `upstream-guard: clear`, or `upstream-guard: carries` followed by the carried
# lines above. Every one of those results exits 0.
#
# pr-landed takes the same usage rule: a missing --base, or a --through that is
# not a full 40- or 64-hex-character SHA, is usage and exits 1. Otherwise it
# fetches <base> from origin into the scratch repository and prints
# `upstream-ancestry: landed` when <through> is an ancestor of that tip,
# `upstream-ancestry: lost` when it is not,
# `upstream-ancestry: unknown: origin refs unavailable` when the fetch fails, and
# `upstream-ancestry: unknown: unresolvable <through>` when <through> does not
# resolve to a commit there. All four exit 0.
#
# Environment:
#   FM_UPSTREAM_REMOTE        remote name to fetch (default: upstream)
#   FM_UPSTREAM_FETCH_TIMEOUT seconds bounding the fetch (default: 60)
#   FM_UPSTREAM_COMMIT_LIMIT  upstream commits listed by check (default: 20)
#   FM_UPSTREAM_GAP_SCAN_LIMIT
#                         how many origin commits each candidate may scan while
#                         proving an ancestry gap (default: 200)
#
# Public upstream being UNAVAILABLE is not the same as the setup being UNSAFE,
# and the two are answered differently. ANY reason the public comparison cannot
# complete - no `upstream` remote at all, a bounded fetch that failed, or a
# fetch that succeeded onto a public repo with no `<remote>/<default>` ref -
# degrades down ONE path with one meaning: `upstream-check: degraded: <reason>`,
# `upstream-status: not-compared`, `reconcile-required: not-applicable`, and
# exit 0, so the ordinary guarded origin-only fast-forward still runs and the
# public comparison is never claimed to have happened. The concrete reason stays
# on the record. Unsafe - a missing origin, an upstream that is really origin,
# an upstream whose PUSH url would let a push reach the public repo, or an
# unusable inventory - still refuses.
#
# Exit: 0 the command completed (read `upstream-status:`, or the guard line);
#       1 usage;
#       2 wrong remote topology or a refusal, or `carried` was given a revision
#         that does not resolve to a commit;
#       4 reconciliation needs a semantic judgement (conflict) - stop and hand the
#         reported paths to the /updatefirstmate conflict path;
#       5 the private-divergence inventory is missing or schema-invalid, so the
#         classification that separates intentional divergence from drift is
#         unavailable - a hard refusal;
#       6 a reconciliation invariant did not hold, or a merge git refused
#         outright never started, or an ancestry repair assertion failed;
#       7 an ancestry gap exists; repair it before reconciling.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
UPSTREAM_REMOTE="${FM_UPSTREAM_REMOTE:-upstream}"
FETCH_TIMEOUT="${FM_UPSTREAM_FETCH_TIMEOUT:-60}"
COMMIT_LIMIT="${FM_UPSTREAM_COMMIT_LIMIT:-20}"
REVIEW=0
ORIGIN_TIP=""
UPSTREAM_TIP=""
# shellcheck source=bin/fm-tangle-lib.sh
. "$SCRIPT_DIR/fm-tangle-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  cat >&2 <<'USAGE'
usage: fm-upstream.sh [check [--review]]
       fm-upstream.sh reconcile [--branch <name>] [--worktree <dir>]
       fm-upstream.sh cleanup --worktree <dir>
       fm-upstream.sh carried <head> <base> <upstream>
       fm-upstream.sh pr-guard --repo-url <url> --pr-ref <refname> --head <full-sha> --base <branch>
       fm-upstream.sh pr-landed --through <full-sha> --base <branch>
       fm-upstream.sh repair-ancestry [--dry-run] [--branch <name>] [--worktree <dir>]
USAGE
}

git_root() { git -C "$FM_ROOT" "$@"; }

# Disposable bare repository sharing this repo's objects. Fetches and later
# merge-tree writes land here, never in the shared object store. SCRATCH is
# removed on exit.
SCRATCH=""
scratch_open() {
  local common
  SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fm-upstream-scratch.XXXXXX")
  git init -q --bare "$SCRATCH"
  common=$(git -C "$FM_ROOT" rev-parse --path-format=absolute --git-common-dir)
  printf '%s\n' "$common/objects" > "$SCRATCH/objects/info/alternates"
  trap 'rm -rf "$SCRATCH"' EXIT
}

sg() { git --git-dir="$SCRATCH" "$@"; }

remote_url() { git_root remote get-url "$1" 2>/dev/null || true; }

remote_push_url() { git_root remote get-url --push "$1" 2>/dev/null || true; }

# The first line of a captured command output, whitespace squeezed, or the given
# fallback when there is nothing to report. A reported reason is never blank.
first_line() {
  local line
  line=$(printf '%s\n' "$1" | sed -n '1p' | tr -s '[:space:]' ' ')
  line=${line# }
  line=${line% }
  printf '%s\n' "${line:-$2}"
}

# Report the remote layout this repo must have for any upstream work to be safe.
# A wrong layout is never worked around: an upstream that is the same repo as
# origin, or one that can still be pushed to, would break the fetch-only rule,
# so both refuse. A remote that is simply absent is different in kind - nothing
# unsafe is configured, there is just nothing public to compare against - so it
# degrades instead, and is still never treated as "nothing new".
DEFAULT_BRANCH=""
ORIGIN_URL=""
UPSTREAM_URL=""
UPSTREAM_PUSH_URL=""
TOPOLOGY_DEGRADED=10
check_topology() {
  ORIGIN_URL=$(remote_url origin)
  UPSTREAM_URL=$(remote_url "$UPSTREAM_REMOTE")
  echo "origin-remote: ${ORIGIN_URL:-none}"
  echo "upstream-remote: ${UPSTREAM_URL:-none}"
  if ! git_root rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "upstream-topology: not-a-git-repo"
    return 1
  fi
  if [ -z "$ORIGIN_URL" ]; then
    echo "upstream-topology: missing-origin-remote"
    return 1
  fi
  DEFAULT_BRANCH=$(fm_default_branch "$FM_ROOT") || {
    echo "upstream-topology: no-default-branch"
    return 1
  }
  echo "default-branch: $DEFAULT_BRANCH"
  if [ -z "$UPSTREAM_URL" ]; then
    echo "upstream-topology: missing-upstream-remote"
    return "$TOPOLOGY_DEGRADED"
  fi
  if [ "$(normalize_url "$ORIGIN_URL")" = "$(normalize_url "$UPSTREAM_URL")" ]; then
    echo "upstream-topology: same-repo-as-origin"
    return 1
  fi
  # Public upstream is fetch-only. Git gives a remote the fetch url as its push
  # url unless one is set, so the default configuration is exactly the one that
  # lets an accidental `git push upstream` reach the public repo. Refuse until
  # pushing there is disabled.
  UPSTREAM_PUSH_URL=$(remote_push_url "$UPSTREAM_REMOTE")
  echo "upstream-push-url: ${UPSTREAM_PUSH_URL:-none}"
  if [ -n "$UPSTREAM_PUSH_URL" ] \
    && [ "$(normalize_url "$UPSTREAM_PUSH_URL")" = "$(normalize_url "$UPSTREAM_URL")" ]; then
    echo "upstream-topology: upstream-push-enabled"
    echo "upstream-topology-fix: git remote set-url --push $UPSTREAM_REMOTE DISABLED"
    return 1
  fi
  echo "upstream-topology: ok"
  return 0
}

normalize_url() {
  # Compare remotes by identity, not by spelling: trailing slash, .git suffix,
  # and scp-style vs https form all name the same repository.
  printf '%s\n' "$1" \
    | sed -e 's#/*$##' -e 's#\.git$##' -e 's#^git@\([^:]*\):#https://\1/#' -e 's#^ssh://git@#https://#'
}

# The one way an unavailable public upstream is reported, whatever made it
# unavailable. It is never "current" and never "nothing new"; the caller is
# expected to carry on with the ordinary origin-only update and say plainly that
# the public comparison did not run.
report_degraded() {
  echo "upstream-check: degraded: $1, public comparison did not run"
  echo "upstream-status: not-compared"
  echo "reconcile-required: not-applicable"
}

# In review mode both fetches stay in the caller's bounded process group.
run_fetch() {
  if [ "$REVIEW" -eq 1 ]; then
    GIT_TERMINAL_PROMPT=0 "$@"
  else
    fm_run_timed "$FETCH_TIMEOUT" "$@"
  fi
}

fetch_upstream() {
  local out rc
  local -a args
  [ "$FETCH_TIMEOUT" -gt 0 ] 2>/dev/null || FETCH_TIMEOUT=60
  args=(fetch "$UPSTREAM_REMOTE" --prune)
  if [ "$REVIEW" -eq 1 ]; then
    # Keep a configured refmap, pruning policy, hooks or submodule settings
    # from widening the unattended fetch beyond the one remote-tracking ref.
    args=(-c core.hooksPath=/dev/null fetch --no-prune --no-prune-tags --no-tags
      --no-recurse-submodules --no-auto-maintenance --no-write-fetch-head --refmap=
      -- "$UPSTREAM_REMOTE" "+refs/heads/$DEFAULT_BRANCH:refs/remotes/$UPSTREAM_REMOTE/$DEFAULT_BRANCH")
  fi
  set +e
  out=$(run_fetch git -C "$FM_ROOT" "${args[@]}" 2>&1)
  rc=$?
  set -e
  if [ "$rc" -eq 124 ]; then
    echo "upstream-fetch: failed: timed out after ${FETCH_TIMEOUT}s"
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    echo "upstream-fetch: failed: $(first_line "$out" "git fetch exited with status $rc")"
    return 1
  fi
  echo "upstream-fetch: ok"
  return 0
}

# Classify origin against upstream and set UPSTREAM_STATUS.
UPSTREAM_STATUS=""
NEW_COMMITS=0
UNAVAILABLE_REASON=""
# Set only when classify proves an ancestry gap. Empty otherwise.
GAP_THROUGH=""
GAP_COMMITS=0
GAP_CANDIDATE=""
GAP_CANDIDATE_REF=""
GAP_PROOF=""
GAP_ANCHOR=""

# 0 when `git merge-tree --write-tree` of the two commits yields exactly $want.
# A conflict or an unsupported invocation is not a match.
gap_tree_matches() {
  local left=$1 right=$2 want=$3 mt
  mt=$(sg merge-tree --write-tree "$left" "$right" 2>/dev/null) || return 1
  [ "$(printf '%s\n' "$mt" | sed -n '1p')" = "$want" ]
}

# Prove that a diverged comparison is upstream content landed without its
# parents. Returns 0 and sets the GAP_* globals when a candidate proves it,
# and 1 when it does not. current and contained never reach here: a gap that
# cannot be proven stays diverged.
find_ancestry_gap() {
  local origin_ref=$1 upstream_ref=$2
  local O U otree candidates c cref up b0 seen kind anchor n taken
  local best="" bestc="" bestref="" bestkind="" bestanchor="" bestn=-1
  local fetch_out fetch_rc scans s want gap_scan_limit
  gap_scan_limit="${FM_UPSTREAM_GAP_SCAN_LIMIT:-200}"
  GAP_THROUGH=""
  GAP_COMMITS=0
  GAP_CANDIDATE=""
  GAP_CANDIDATE_REF=""
  GAP_PROOF=""
  GAP_ANCHOR=""
  O=$(git_root rev-parse "$origin_ref^{commit}")
  U=$(git_root rev-parse "$upstream_ref^{commit}")
  scratch_open
  if ! sg merge-tree -h 2>&1 | grep -q -- '--write-tree'; then
    echo "upstream-ancestry-proof: unavailable: git merge-tree --write-tree is not supported"
    return 1
  fi
  set +e
  fetch_out=$(run_fetch git --git-dir="$SCRATCH" fetch -q "$ORIGIN_URL" \
    '+refs/pull/*/head:refs/cand/pull/*' \
    '+refs/merge-requests/*/head:refs/cand/mr/*' 2>&1)
  fetch_rc=$?
  set -e
  if [ "$fetch_rc" -ne 0 ]; then
    echo "upstream-ancestry-candidates: local-only: $(first_line "$fetch_out" "git fetch exited with status $fetch_rc")"
  fi
  # One ref per commit. The ref is how repair copies a candidate that
  # exists only in this scratch repository into the main object store.
  candidates=$(
    {
      sg for-each-ref --format='%(objectname) %(refname)' refs/cand
      git_root for-each-ref --format='%(objectname) %(refname)' refs/remotes/origin refs/heads
    } | sort -k1,1 -k2,2 -u
  )
  otree=$(sg rev-parse "$O^{tree}")
  taken=" "
  while IFS=' ' read -r c cref; do
    [ -n "$c" ] || continue
    case "$taken" in
      *" $c "*) continue ;;
    esac
    taken="$taken$c "
    up=$(sg merge-base "$c" "$U" 2>/dev/null) || continue
    # F1: U' is not an ancestor of O. The merge base equaling U' is that test.
    seen=$(sg merge-base "$up" "$O" 2>/dev/null) || continue
    [ "$seen" = "$up" ] && continue
    b0=$(sg merge-base "$O" "$c" 2>/dev/null) || continue
    # F2: the fork from origin is not an ancestor of upstream.
    seen=$(sg merge-base "$b0" "$U" 2>/dev/null) || continue
    [ "$seen" = "$b0" ] && continue
    kind=""
    anchor=""
    if gap_tree_matches "$O" "$c" "$otree"; then
      kind=tip
      anchor=$O
    else
      scans=""
      # A zero limit scans nothing. macOS head rejects -n 0, so skip the
      # pipeline rather than treating that refusal as a failed proof.
      if [ "$gap_scan_limit" -gt 0 ] 2>/dev/null; then
        scans=$(sg rev-list --first-parent --reverse --max-parents=1 "$b0..$O" | head -n "$gap_scan_limit" || true)
      fi
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        want=$(sg rev-parse "$s^{tree}")
        if gap_tree_matches "$s^1" "$c" "$want"; then
          kind=squash
          anchor=$s
          break
        fi
      done <<EOF
$scans
EOF
    fi
    [ -n "$kind" ] || continue
    n=$(sg rev-list --count "$O..$up")
    if [ "$n" -gt "$bestn" ] || { [ "$n" -eq "$bestn" ] && [ "$c" \< "$bestc" ]; }; then
      bestn=$n
      best=$up
      bestc=$c
      bestref=$cref
      bestkind=$kind
      bestanchor=$anchor
    fi
  done <<EOF
$candidates
EOF
  [ -n "$best" ] || return 1
  GAP_THROUGH=$best
  GAP_COMMITS=$bestn
  GAP_CANDIDATE=$bestc
  GAP_CANDIDATE_REF=$bestref
  GAP_PROOF=$bestkind
  GAP_ANCHOR=$bestanchor
  return 0
}

# A proving commit may exist only as a pull-request head fetched into the
# scratch repository. Copy it in under a ref that is not a branch, so the
# repair merge can see the object, then drop that ref. The merge itself keeps
# the object reachable.
import_gap_candidate() {
  if git_root cat-file -e "${GAP_CANDIDATE}^{commit}" >/dev/null 2>&1; then
    return 0
  fi
  if [ -z "$GAP_CANDIDATE_REF" ]; then
    return 1
  fi
  if ! git_root fetch -q "$SCRATCH" "+${GAP_CANDIDATE_REF}:refs/fm-upstream/repair-candidate"; then
    return 1
  fi
  git_root cat-file -e "${GAP_CANDIDATE}^{commit}" >/dev/null 2>&1
}

drop_repair_candidate_ref() {
  git_root update-ref -d refs/fm-upstream/repair-candidate >/dev/null 2>&1 || true
}

classify() {
  local origin_ref="refs/remotes/origin/$DEFAULT_BRANCH" upstream_ref="refs/remotes/$UPSTREAM_REMOTE/$DEFAULT_BRANCH"
  local cherry equivalent sha
  if ! ORIGIN_TIP=$(git_root rev-parse --verify --quiet "$origin_ref^{commit}"); then
    UNAVAILABLE_REASON="origin/$DEFAULT_BRANCH does not exist"
    return 1
  fi
  if ! UPSTREAM_TIP=$(git_root rev-parse --verify --quiet "$upstream_ref^{commit}"); then
    UNAVAILABLE_REASON="$UPSTREAM_REMOTE/$DEFAULT_BRANCH does not exist"
    return 1
  fi
  echo "upstream-ref: $UPSTREAM_REMOTE/$DEFAULT_BRANCH $(git_root rev-parse --short "$UPSTREAM_TIP")"
  echo "origin-ref: origin/$DEFAULT_BRANCH $(git_root rev-parse --short "$ORIGIN_TIP")"
  if [ "$REVIEW" -eq 1 ]; then
    echo "upstream-tip: $UPSTREAM_TIP"
    echo "origin-tip: $ORIGIN_TIP"
  fi
  if ! cherry=$(git_root cherry "$ORIGIN_TIP" "$UPSTREAM_TIP" 2>/dev/null); then
    UNAVAILABLE_REASON="git cherry could not compare the upstream and origin tips"
    return 1
  fi
  NEW_COMMITS=$(printf '%s\n' "$cherry" | grep -c '^+ ' || true)
  equivalent=$(printf '%s\n' "$cherry" | grep -c '^- ' || true)
  if [ -z "$cherry" ]; then
    UPSTREAM_STATUS=current
  elif [ "$NEW_COMMITS" -eq 0 ]; then
    UPSTREAM_STATUS=contained
  elif find_ancestry_gap "$ORIGIN_TIP" "$UPSTREAM_TIP"; then
    UPSTREAM_STATUS=ancestry-gap
    if ! cherry=$(git_root cherry "$ORIGIN_TIP" "$UPSTREAM_TIP" "$GAP_THROUGH" 2>/dev/null); then
      UNAVAILABLE_REASON="git cherry could not compare changes after the ancestry gap"
      return 1
    fi
    NEW_COMMITS=$(printf '%s\n' "$cherry" | grep -c '^+ ' || true)
    equivalent=$(printf '%s\n' "$cherry" | grep -c '^- ' || true)
  else
    UPSTREAM_STATUS=diverged
  fi
  echo "upstream-new-commits: $NEW_COMMITS"
  echo "upstream-equivalent-commits: $equivalent"
  echo "upstream-status: $UPSTREAM_STATUS"
  if [ "$UPSTREAM_STATUS" = ancestry-gap ]; then
    echo "upstream-ancestry-gap-through: $GAP_THROUGH"
    echo "upstream-ancestry-gap-commits: $GAP_COMMITS"
    echo "upstream-ancestry-gap-candidate: $GAP_CANDIDATE"
    echo "upstream-ancestry-gap-proof: $GAP_PROOF $GAP_ANCHOR"
  fi
  printf '%s\n' "$cherry" | grep '^+ ' | head -"$COMMIT_LIMIT" | while read -r _ sha; do
    [ -n "$sha" ] || continue
    echo "upstream-commit: $(git_root rev-parse --short "$sha") $(git_root log -1 --format=%s "$sha")"
  done
  if [ "$NEW_COMMITS" -gt "$COMMIT_LIMIT" ]; then
    echo "upstream-commit-list-truncated: $COMMIT_LIMIT of $NEW_COMMITS"
  fi
  return 0
}

# Every condition that can stop the public comparison from completing, gathered
# in one place. Each one sets UNAVAILABLE_REASON and returns non-zero, and both
# commands answer that the same way, so a further way for the comparison to be
# unavailable joins this path rather than growing a branch of its own.
# UPSTREAM_COMPARED is the single signal that a comparison against public
# upstream actually happened on THIS run.
UPSTREAM_COMPARED=0
attempt_comparison() {
  local topology_rc=$1
  UNAVAILABLE_REASON=""
  if [ "$topology_rc" -eq "$TOPOLOGY_DEGRADED" ]; then
    UNAVAILABLE_REASON="no $UPSTREAM_REMOTE remote"
    return 1
  fi
  fetch_upstream || {
    UNAVAILABLE_REASON="public upstream unreachable"
    return 1
  }
  classify || return 1
  UPSTREAM_COMPARED=1
  return 0
}

# Run the inventory owner and pass its lines straight through. A missing or
# schema-invalid inventory is a hard refusal, not a note: without it, nothing
# here can tell intentional private divergence from accidental drift, so the
# caller must stop rather than reconcile as if the inventory had answered.
# The upstream side of the comparison is offered ONLY when this run actually
# compared against public upstream. A cached ref from an earlier run says what
# public upstream looked like then, and answering with it on a degraded run
# would contradict the same run's "the public comparison did not run".
report_inventory() {
  local root=$1 head=$2 base upstream_arg out rc
  base=""
  upstream_arg=""
  if [ "$UPSTREAM_COMPARED" -eq 1 ]; then
    upstream_arg="$UPSTREAM_REMOTE/$DEFAULT_BRANCH"
    if [ "$REVIEW" -eq 1 ]; then
      upstream_arg=$UPSTREAM_TIP
      head=$ORIGIN_TIP
    fi
    if [ "$UPSTREAM_STATUS" = ancestry-gap ]; then
      base=$GAP_THROUGH
    else
      base=$(git -C "$root" merge-base "$ORIGIN_TIP" "$upstream_arg" 2>/dev/null || true)
    fi
  fi
  set +e
  out=$("$SCRIPT_DIR/fm-private-divergence.sh" --root "$root" \
    ${base:+--base "$base"} --head "$head" \
    ${upstream_arg:+--upstream "$upstream_arg"} 2>&1)
  rc=$?
  set -e
  printf '%s\n' "$out"
  [ "$rc" -eq 0 ] || return 5
  return 0
}

cmd_check() {
  local rc=0
  check_topology || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq "$TOPOLOGY_DEGRADED" ] || return 2
  if ! attempt_comparison "$rc"; then
    report_degraded "$UNAVAILABLE_REASON"
    report_inventory "$FM_ROOT" "origin/$DEFAULT_BRANCH" || return 5
    return 0
  fi
  case "$UPSTREAM_STATUS" in
    ancestry-gap)
      if [ "$NEW_COMMITS" -gt 0 ]; then
        echo "reconcile-required: after-ancestry-repair"
      else
        echo "reconcile-required: no"
      fi
      echo "ancestry-repair: bin/fm-upstream.sh repair-ancestry"
      ;;
    diverged)
      echo "reconcile-required: yes"
      ;;
    *)
      echo "reconcile-required: no"
      ;;
  esac
  report_inventory "$FM_ROOT" "origin/$DEFAULT_BRANCH" || return 5
  return 0
}

cmd_reconcile() {
  local branch="" worktree="" upstream_ref origin_ref before_head merge_out merge_rc conflicts out rc
  local through_short
  while [ $# -gt 0 ]; do
    case "$1" in
      --branch) branch=${2:-}; shift 2 || return 1 ;;
      --worktree) worktree=${2:-}; shift 2 || return 1 ;;
      *) usage; return 1 ;;
    esac
  done
  rc=0
  check_topology || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq "$TOPOLOGY_DEGRADED" ] || return 2
  if ! attempt_comparison "$rc"; then
    report_degraded "$UNAVAILABLE_REASON"
    echo "reconcile: not-required: no public upstream comparison was possible"
    return 0
  fi
  if [ "$UPSTREAM_STATUS" = ancestry-gap ]; then
    through_short=$(git_root rev-parse --short "$GAP_THROUGH")
    echo "reconcile: refused: ancestry-gap through $through_short, upstream is already present by content but not by ancestry"
    echo "reconcile-recovery: bin/fm-upstream.sh repair-ancestry, land that pull request with a merge commit, then rerun"
    return 7
  fi
  if [ "$UPSTREAM_STATUS" != diverged ]; then
    echo "reconcile: not-required: upstream is $UPSTREAM_STATUS"
    return 0
  fi

  origin_ref="origin/$DEFAULT_BRANCH"
  upstream_ref="$UPSTREAM_REMOTE/$DEFAULT_BRANCH"
  # The pull request this prepares can only ever target origin. Say so on the
  # record, so a reader never has to infer that upstream is fetch-only.
  echo "pr-target: origin $ORIGIN_URL"
  echo "push-to-upstream: never"

  branch=${branch:-"fm/upstream-reconcile-$(git_root rev-parse --short "$upstream_ref")"}
  worktree=${worktree:-"$STATE/upstream-reconcile/$(printf '%s' "$branch" | tr '/' '-')"}
  if git_root show-ref --verify --quiet "refs/heads/$branch"; then
    echo "reconcile: skipped: branch $branch already exists"
    echo "reconcile-recovery: inspect $branch and delete it once its work has landed or is not wanted, then rerun; or rerun with --branch <name>"
    return 2
  fi
  if [ -e "$worktree" ]; then
    echo "reconcile: skipped: worktree path $worktree already exists"
    echo "reconcile-recovery: fm-upstream.sh cleanup --worktree $worktree, then rerun; or rerun with --worktree <dir>"
    return 2
  fi

  before_head=$(git_root rev-parse HEAD)
  mkdir -p "$(dirname "$worktree")"
  if ! out=$(git_root worktree add -q -b "$branch" "$worktree" "$origin_ref" 2>&1); then
    echo "reconcile: skipped: cannot create isolated worktree: $(printf '%s\n' "$out" | head -1)"
    return 2
  fi
  echo "reconcile-worktree: $worktree"
  echo "reconcile-branch: $branch"

  set +e
  merge_out=$(git -C "$worktree" merge --no-ff --no-edit "$upstream_ref" 2>&1)
  merge_rc=$?
  set -e
  if [ "$merge_rc" -ne 0 ]; then
    conflicts=$(git -C "$worktree" diff --name-only --diff-filter=U 2>/dev/null || true)
    git -C "$worktree" merge --abort >/dev/null 2>&1 || true
    discard_scratch "$worktree" "$branch"
    assert_active_checkout "$before_head" || return 6
    # A merge git refused outright never started, so there is nothing for a
    # reconciliation to judge; only unmerged paths mean a real semantic conflict.
    if [ -z "$conflicts" ]; then
      echo "reconcile: failed: the merge could not start: $(first_line "$merge_out" "git merge exited with status $merge_rc")"
      return 6
    fi
    echo "reconcile: conflict"
    printf '%s\n' "$conflicts" | sed 's|^|reconcile-conflict-path: |'
    echo "reconcile-next: dispatch a bounded reconciliation worker for the listed paths, nothing was changed"
    return 4
  fi

  # A merge onto origin/<default> keeps every private commit reachable by
  # construction; assert it rather than assume it.
  if ! git -C "$worktree" merge-base --is-ancestor "$origin_ref" HEAD; then
    discard_scratch "$worktree" "$branch"
    echo "reconcile: failed: private commits are not preserved on $branch"
    return 6
  fi
  echo "private-commits: preserved"
  if ! assert_active_checkout "$before_head"; then
    discard_scratch "$worktree" "$branch"
    return 6
  fi
  echo "reconcile-merged-commits: $(git_root rev-list --count "$origin_ref..$upstream_ref")"
  if ! report_inventory "$worktree" HEAD; then
    discard_scratch "$worktree" "$branch"
    return 5
  fi
  echo "reconcile-upstream-tip: $(git_root rev-parse "$upstream_ref")"
  echo "merge-method-required: merge"
  echo "reconcile: ready"
  return 0
}

# A reconciliation that does not reach `reconcile: ready` leaves nothing behind
# to block the next attempt: the branch name is deterministic, so a kept scratch
# branch would refuse every retry. The scratch carries no work of its own - it is
# origin/<default> plus a merge reproducible from the two refs - so removing it
# discards nothing. Work that is NOT reproducible is never removed: an
# uncommitted change means the scratch is kept and its recovery is spelled out.
discard_scratch() {
  local worktree=$1 branch=$2 out
  if [ -n "$(git -C "$worktree" status --porcelain 2>/dev/null | head -1)" ]; then
    echo "reconcile-scratch: kept $worktree on $branch, it has uncommitted work"
    echo "reconcile-recovery: inspect that worktree, then fm-upstream.sh cleanup --worktree $worktree and delete $branch before rerunning"
    return 0
  fi
  if ! out=$(git_root worktree remove --force "$worktree" 2>&1); then
    echo "reconcile-scratch: kept $worktree on $branch, the worktree could not be removed: $(first_line "$out" "git worktree remove failed")"
    echo "reconcile-recovery: remove that worktree by hand, then delete $branch before rerunning; or rerun with --branch <name> and --worktree <dir>"
    return 0
  fi
  if ! out=$(git_root branch -D "$branch" 2>&1); then
    echo "reconcile-scratch: kept branch $branch, it could not be deleted: $(first_line "$out" "git branch -D failed")"
    echo "reconcile-recovery: delete $branch by hand before rerunning; or rerun with --branch <name>"
    return 0
  fi
  echo "reconcile-scratch: discarded, nothing was left behind"
}

# The active checkout is never moved by unmerged reconciliation work. Prove it
# rather than trusting that no command touched it. Both invariants are asserted
# BEFORE any `reconcile:` decision line is printed, so a failed assertion can
# never be read as a decision.
assert_active_checkout() {
  local before=$1 now
  now=$(git_root rev-parse HEAD)
  if [ "$now" = "$before" ]; then
    echo "active-checkout: unchanged"
  else
    echo "reconcile: failed: the active checkout moved during reconciliation"
    echo "active-checkout: MOVED $before..$now" >&2
    return 1
  fi
}

cmd_cleanup() {
  local worktree="" out
  while [ $# -gt 0 ]; do
    case "$1" in
      --worktree) worktree=${2:-}; shift 2 || return 1 ;;
      *) usage; return 1 ;;
    esac
  done
  [ -n "$worktree" ] || { usage; return 1; }
  if [ ! -d "$worktree" ]; then
    echo "cleanup: skipped: $worktree is not a directory"
    return 2
  fi
  if [ -n "$(git -C "$worktree" status --porcelain 2>/dev/null | head -1)" ]; then
    echo "cleanup: skipped: $worktree has uncommitted work"
    return 2
  fi
  if ! out=$(git_root worktree remove "$worktree" 2>&1); then
    echo "cleanup: skipped: $(printf '%s\n' "$out" | head -1)"
    return 2
  fi
  echo "cleanup: removed $worktree (branch kept)"
  return 0
}

# Bounded fetch into the scratch repository. Never targets $FM_ROOT.
# A non-zero status is returned to the caller; set -e must not swallow it.
scratch_fetch() {
  local rc
  set +e
  fm_run_timed "$FETCH_TIMEOUT" git --git-dir="$SCRATCH" fetch -q "$@"
  rc=$?
  set -e
  return "$rc"
}

# Commits that <head> and <upstream> share which <base> does not contain.
# All three revisions must already resolve in the scratch repository.
# Sets CARRIED_N and CARRIED_THROUGH. An empty merge-base is zero, not an error.
CARRIED_N=0
CARRIED_THROUGH=""
carried_count() {
  local head=$1 base=$2 upstream=$3
  local mbs rc member count best
  local -a tips=()
  CARRIED_N=0
  CARRIED_THROUGH=""
  set +e
  mbs=$(sg merge-base --all "$head" "$upstream" 2>/dev/null)
  rc=$?
  set -e
  if [ "$rc" -ne 0 ] || [ -z "$mbs" ]; then
    return 0
  fi
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    tips+=("$member")
  done <<EOF
$mbs
EOF
  CARRIED_N=$(sg rev-list --count "${tips[@]}" --not "$base")
  best=-1
  for member in "${tips[@]}"; do
    count=$(sg rev-list --count "$member")
    if [ "$count" -gt "$best" ]; then
      best=$count
      CARRIED_THROUGH=$member
    fi
  done
}

print_carried() {
  echo "upstream-carried-commits: $CARRIED_N"
  if [ "$CARRIED_N" -gt 0 ]; then
    echo "upstream-carried-through: $CARRIED_THROUGH"
  fi
}

cmd_carried() {
  local head=${1:-} base=${2:-} upstream=${3:-} rev
  [ $# -eq 3 ] && [ -n "$head" ] && [ -n "$base" ] && [ -n "$upstream" ] || {
    usage
    return 1
  }
  scratch_open
  for rev in "$head" "$base" "$upstream"; do
    if ! sg cat-file -e "${rev}^{commit}" >/dev/null 2>&1; then
      echo "carried: unresolvable: $rev"
      return 2
    fi
  done
  carried_count "$head" "$base" "$upstream"
  print_carried
  return 0
}

cmd_pr_guard() {
  local repo_url="" pr_ref="" head="" base="" origin_url upstream_url
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo-url) repo_url=${2:-}; shift 2 || { usage; return 1; } ;;
      --pr-ref) pr_ref=${2:-}; shift 2 || { usage; return 1; } ;;
      --head) head=${2:-}; shift 2 || { usage; return 1; } ;;
      --base) base=${2:-}; shift 2 || { usage; return 1; } ;;
      *) usage; return 1 ;;
    esac
  done
  if [ -z "$repo_url" ] || [ -z "$pr_ref" ] || [ -z "$base" ] \
    || ! [[ "$head" =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]]; then
    usage
    return 1
  fi
  # No network until the request is actually about this home's origin.
  origin_url=$(remote_url origin)
  if [ "$(normalize_url "$repo_url")" != "$(normalize_url "$origin_url")" ]; then
    echo "upstream-guard: not-applicable: $repo_url is not this home's origin"
    return 0
  fi
  upstream_url=$(remote_url "$UPSTREAM_REMOTE")
  if [ -z "$upstream_url" ]; then
    echo "upstream-guard: not-applicable: no $UPSTREAM_REMOTE remote"
    return 0
  fi
  if ! DEFAULT_BRANCH=$(fm_default_branch "$FM_ROOT"); then
    echo "upstream-guard: unknown: no default branch"
    return 0
  fi
  scratch_open
  if ! scratch_fetch "$upstream_url" "+refs/heads/${DEFAULT_BRANCH}:refs/guard/upstream"; then
    echo "upstream-guard: unknown: public upstream unreachable"
    return 0
  fi
  if ! scratch_fetch "$origin_url" "+refs/heads/${base}:refs/guard/base" "+${pr_ref}:refs/guard/head"; then
    echo "upstream-guard: unknown: origin refs unavailable"
    return 0
  fi
  # Judge the caller-supplied commit, not refs/guard/head. It is available from
  # the pull-request ref only when that ref can reach it; an object visible
  # solely through the alternates is not.
  if ! sg cat-file -e "${head}^{commit}" >/dev/null 2>&1 \
    || ! sg merge-base --is-ancestor "$head" refs/guard/head >/dev/null 2>&1; then
    echo "upstream-guard: unknown: head $head is not available from $pr_ref"
    return 0
  fi
  carried_count "$head" refs/guard/base refs/guard/upstream
  if [ "$CARRIED_N" -eq 0 ]; then
    echo "upstream-guard: clear"
    return 0
  fi
  echo "upstream-guard: carries"
  print_carried
  return 0
}

cmd_pr_landed() {
  local through="" base="" origin_url rc
  while [ $# -gt 0 ]; do
    case "$1" in
      --through) through=${2:-}; shift 2 || { usage; return 1; } ;;
      --base) base=${2:-}; shift 2 || { usage; return 1; } ;;
      *) usage; return 1 ;;
    esac
  done
  if [ -z "$base" ] || ! [[ "$through" =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]]; then
    usage
    return 1
  fi
  origin_url=$(remote_url origin)
  scratch_open
  if ! scratch_fetch "$origin_url" "+refs/heads/${base}:refs/guard/base"; then
    echo "upstream-ancestry: unknown: origin refs unavailable"
    return 0
  fi
  if sg merge-base --is-ancestor "$through" refs/guard/base >/dev/null 2>&1; then
    echo "upstream-ancestry: landed"
  else
    rc=$?
    if [ "$rc" -eq 1 ]; then
      echo "upstream-ancestry: lost"
    else
      echo "upstream-ancestry: unknown: unresolvable $through"
    fi
  fi
  return 0
}

# Record a proven ancestry gap as a merge that changes no file. Any other
# comparison result needs no repair. The merge uses `-s ours` only after the
# proof: it records the candidate as a parent and keeps origin's tree, so a
# later private revert of an upstream hunk survives.
cmd_repair_ancestry() {
  local dry=0 branch="" worktree="" rc=0
  local origin_ref before_head origin_sha origin_tree head_tree p1 p2 out short_through
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=1; shift ;;
      --branch) branch=${2:-}; shift 2 || return 1 ;;
      --worktree) worktree=${2:-}; shift 2 || return 1 ;;
      *) usage; return 1 ;;
    esac
  done
  check_topology || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq "$TOPOLOGY_DEGRADED" ] || return 2
  if ! attempt_comparison "$rc"; then
    report_degraded "$UNAVAILABLE_REASON"
    echo "repair: not-required: upstream is not-compared"
    return 0
  fi
  if [ "$UPSTREAM_STATUS" != ancestry-gap ]; then
    echo "repair: not-required: upstream is $UPSTREAM_STATUS"
    return 0
  fi
  if [ "$dry" -eq 1 ]; then
    echo "repair: dry-run"
    return 0
  fi

  origin_ref="origin/$DEFAULT_BRANCH"
  short_through=$(git_root rev-parse --short "$GAP_THROUGH")
  branch=${branch:-"fm/upstream-ancestry-repair-$short_through"}
  worktree=${worktree:-"$STATE/upstream-reconcile/$(printf '%s' "$branch" | tr '/' '-')"}
  before_head=$(git_root rev-parse HEAD)
  mkdir -p "$(dirname "$worktree")"
  if ! out=$(git_root worktree add -q -b "$branch" "$worktree" "$origin_ref" 2>&1); then
    echo "repair: failed: cannot create isolated worktree: $(first_line "$out" "git worktree add failed")"
    return 6
  fi
  if ! import_gap_candidate; then
    drop_repair_candidate_ref
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: candidate is not available"
    return 6
  fi
  if ! out=$(git -C "$worktree" merge -s ours --no-ff --no-edit \
    -m "Record upstream ancestry through $short_through" "$GAP_CANDIDATE" 2>&1); then
    git -C "$worktree" merge --abort >/dev/null 2>&1 || true
    drop_repair_candidate_ref
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: merge"
    return 6
  fi
  drop_repair_candidate_ref
  origin_sha=$(git_root rev-parse "$origin_ref")
  origin_tree=$(git_root rev-parse "$origin_ref^{tree}")
  head_tree=$(git -C "$worktree" rev-parse 'HEAD^{tree}')
  if [ "$head_tree" != "$origin_tree" ]; then
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: tree changed"
    return 6
  fi
  if ! git -C "$worktree" merge-base --is-ancestor "$GAP_THROUGH" HEAD; then
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: upstream ancestry was not recorded"
    return 6
  fi
  p1=$(git -C "$worktree" rev-parse 'HEAD^1')
  p2=$(git -C "$worktree" rev-parse 'HEAD^2' 2>/dev/null || true)
  if [ "$p1" != "$origin_sha" ] || [ "$p2" != "$GAP_CANDIDATE" ]; then
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: parents are not the origin tip and the candidate"
    return 6
  fi
  if ! assert_active_checkout "$before_head"; then
    discard_scratch "$worktree" "$branch"
    echo "repair: failed: active checkout moved"
    return 6
  fi
  echo "repair-worktree: $worktree"
  echo "repair-branch: $branch"
  echo "repair-tree: unchanged"
  echo "repair-parents: $origin_sha $GAP_CANDIDATE"
  echo "merge-method-required: merge"
  echo "repair: ready"
  return 0
}

# The watcher already owns supervision and the scheduled probe must leave its
# guard episode records alone.
if [ "$#" -ne 2 ] || [ "$1" != check ] || [ "$2" != --review ]; then
  "$SCRIPT_DIR/fm-guard.sh" || true
fi

case "${1:-check}" in
  --help|-h) usage; exit 0 ;;
  check)
    shift || true
    if [ "$#" -eq 1 ] && [ "$1" = --review ]; then REVIEW=1; shift; fi
    [ $# -eq 0 ] || { usage; exit 1; }
    cmd_check ;;
  reconcile) shift; cmd_reconcile "$@" ;;
  cleanup) shift; cmd_cleanup "$@" ;;
  repair-ancestry) shift; cmd_repair_ancestry "$@" ;;
  carried) shift; cmd_carried "$@" ;;
  pr-guard) shift; cmd_pr_guard "$@" ;;
  pr-landed) shift; cmd_pr_landed "$@" ;;
  *) usage; exit 1 ;;
esac
