#!/usr/bin/env bash
# fm-nm-gate-check.sh: a no-mistakes gate that records an older posture than its
# clone is reported read-only, and fm-spawn refuses a no-mistakes ship behind one.
# Fixtures are throwaway repos under a temporary directory with a temporary
# NM_HOME; the real ~/.no-mistakes is never read or written.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CHECK="$ROOT/bin/fm-nm-gate-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-nm-gate-check)
export NM_HOME="$TMP_ROOT/nm-home"
mkdir -p "$NM_HOME"

GIT_ID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')

# make_pair <name> <clone-format> <gate-format> [origin-url]
# Echoes "<clone>|<gate>" with the clone's no-mistakes remote pointing at the gate.
make_pair() {
  local name=$1 cfmt=$2 gfmt=$3 origin=${4:-https://github.com/example/proj.git}
  local dir="$TMP_ROOT/$name" clone gate
  clone="$dir/clone"
  gate="$dir/gate.git"
  mkdir -p "$dir"
  git init --quiet --object-format="$cfmt" -b main "$clone"
  printf 'base\n' > "$clone/README.md"
  git -C "$clone" add README.md
  git -C "$clone" "${GIT_ID[@]}" commit -qm initial
  git -C "$clone" remote add origin "$origin"
  git init --quiet --bare --object-format="$gfmt" "$gate"
  git --git-dir="$gate" remote add origin "$origin"
  mkdir -p "$gate/hooks"
  : > "$gate/hooks/pre-receive"
  : > "$gate/hooks/post-receive"
  git -C "$clone" remote add no-mistakes "$gate"
  printf '%s|%s\n' "$clone" "$gate"
}

run_check() {
  OUT=$("$CHECK" "$@" 2>&1)
  RC=$?
}

test_matching_sha1_gate_is_clean() {
  local rec
  rec=$(make_pair ok sha1 sha1)
  run_check "${rec%%|*}"
  expect_code 0 "$RC" "a matching gate should pass"
  [ -z "$OUT" ] || fail "a matching gate should print nothing: $OUT"
  pass "sha1 clone behind a sha1 gate is clean"
}

test_trailing_dot_git_on_origin_is_not_drift() {
  local rec
  rec=$(make_pair dotgit sha1 sha1 https://github.com/example/proj)
  git --git-dir="${rec##*|}" remote set-url origin https://github.com/example/proj.git
  run_check "${rec%%|*}"
  expect_code 0 "$RC" "origins differing only by .git should pass"
  pass "a trailing .git on one origin is not drift"
}

test_sha256_clone_behind_sha1_gate_is_reported() {
  local rec clone gate
  rec=$(make_pair fmt sha256 sha1)
  clone=${rec%%|*}
  gate=${rec##*|}
  run_check "$clone"
  expect_code 1 "$RC" "an object-format mismatch should fail"
  assert_contains "$OUT" "object-format mismatch" "the mismatch was not named"
  assert_contains "$OUT" "git init --bare --object-format=sha256 $gate" "the remedy was not named"
  assert_contains "$OUT" "no-mistakes init" "the remedy omitted no-mistakes init"
  [ "$(git --git-dir="$gate" rev-parse --show-object-format)" = sha1 ] || fail "the check must not touch the gate"
  pass "sha256 clone behind a sha1 gate is reported with its remedy"
}

test_recorded_runs_are_called_out_in_the_remedy() {
  local rec gate id
  rec=$(make_pair runs sha256 sha1)
  gate=${rec##*|}
  id=$(basename "$gate" .git)
  sqlite3 "$NM_HOME/state.sqlite" \
    "CREATE TABLE IF NOT EXISTS runs (id TEXT, repo_id TEXT); INSERT INTO runs VALUES ('r1', '$id');"
  run_check "${rec%%|*}"
  expect_code 1 "$RC" "mismatch with runs should still fail"
  assert_contains "$OUT" "1 recorded run(s)" "recorded runs were not called out"
  rm -f "$NM_HOME/state.sqlite"
  pass "recorded runs on a mismatched gate are called out"
}

test_origin_drift_is_reported() {
  local rec gate
  rec=$(make_pair origin sha1 sha1 https://github.com/example/vantage.git)
  gate=${rec##*|}
  git --git-dir="$gate" remote set-url origin https://github.com/example/portfolio-visibility.git
  run_check "${rec%%|*}"
  expect_code 1 "$RC" "origin drift should fail"
  assert_contains "$OUT" "origin mismatch" "origin drift was not named"
  assert_contains "$OUT" "remote set-url origin https://github.com/example/vantage.git" "the origin remedy was not named"
  pass "a gate origin naming a renamed repository is reported"
}

test_missing_hooks_are_reported_one_per_line() {
  local rec gate
  rec=$(make_pair hooks sha1 sha1)
  gate=${rec##*|}
  rm "$gate/hooks/pre-receive" "$gate/hooks/post-receive"
  run_check "${rec%%|*}"
  expect_code 1 "$RC" "missing hooks should fail"
  assert_contains "$OUT" "hooks/pre-receive" "pre-receive was not named"
  assert_contains "$OUT" "hooks/post-receive" "post-receive was not named"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 2 ] || fail "each mismatch should be its own line: $OUT"
  pass "each missing managed hook is its own line"
}

test_gate_remote_to_missing_path_is_reported() {
  local rec clone
  rec=$(make_pair gone sha1 sha1)
  clone=${rec%%|*}
  rm -rf "${rec##*|}"
  run_check "$clone"
  expect_code 1 "$RC" "a missing gate directory should fail"
  assert_contains "$OUT" "gate missing" "the missing gate was not named"
  pass "a no-mistakes remote at a nonexistent path is reported"
}

test_clone_without_gate_remote_is_out_of_scope() {
  local rec clone
  rec=$(make_pair nogate sha256 sha1)
  clone=${rec%%|*}
  git -C "$clone" remote remove no-mistakes
  run_check "$clone"
  expect_code 0 "$RC" "a clone with no gate remote should pass"
  [ -z "$OUT" ] || fail "a clone with no gate remote should print nothing: $OUT"
  pass "a clone with no no-mistakes remote is out of scope"
}

test_all_walks_registered_clones_read_only() {
  local good bad db before after
  good=$(make_pair all-good sha1 sha1)
  bad=$(make_pair all-bad sha256 sha1)
  db="$NM_HOME/state.sqlite"
  sqlite3 "$db" "CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    INSERT INTO repos VALUES ('a', '${good%%|*}'), ('b', '${bad%%|*}'), ('c', '$TMP_ROOT/vanished');"
  before=$(cksum < "$db")
  run_check --all
  after=$(cksum < "$db")
  expect_code 1 "$RC" "--all should fail when a registered clone drifts"
  assert_contains "$OUT" "${bad%%|*}: no-mistakes gate object-format mismatch" "the drifting clone was not named"
  assert_contains "$OUT" "ok ${good%%|*}" "a clean clone was not listed as ok"
  assert_contains "$OUT" "skipped $TMP_ROOT/vanished: clone missing" "a missing clone was not listed as skipped"
  [ "$before" = "$after" ] || fail "--all must not write the state database"
  rm -f "$db"
  pass "--all lists every registered repo without writing"
}

test_all_skips_repos_it_cannot_check() {
  local nogate notgit db="$NM_HOME/state.sqlite"
  nogate=$(make_pair skip-nogate sha256 sha1)
  git -C "${nogate%%|*}" remote remove no-mistakes
  notgit="$TMP_ROOT/skip-notgit"
  mkdir -p "$notgit"
  sqlite3 "$db" "CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT NOT NULL UNIQUE);
    INSERT INTO repos VALUES ('a', '${nogate%%|*}'), ('b', '$notgit');"
  run_check --all
  expect_code 0 "$RC" "skipped repos must not count as a mismatch"
  assert_contains "$OUT" "skipped ${nogate%%|*}: no gate remote" "a clone without a gate remote was not skipped"
  assert_contains "$OUT" "skipped $notgit: not a git repo" "a non-git directory was not skipped"
  case "$OUT" in *"ok "*) fail "an unchecked repo was reported ok: $OUT" ;; esac
  run_check "${nogate%%|*}"
  expect_code 0 "$RC" "single-clone mode must stay silent for a missing gate remote"
  [ -z "$OUT" ] || fail "single-clone mode printed for a missing gate remote: $OUT"
  rm -f "$db"
  pass "--all skips unchecked repos instead of reporting ok"
}

test_all_reports_database_read_failures() {
  local db="$NM_HOME/state.sqlite"
  run_check --all
  expect_code 2 "$RC" "--all must reject a missing database"
  assert_contains "$OUT" "cannot read registered repos" "missing database error was not stated"
  [ ! -e "$db" ] || fail "--all created the missing database"
  printf 'not a SQLite database\n' > "$db"
  run_check --all
  expect_code 2 "$RC" "--all must reject a corrupt database"
  rm "$db"
  sqlite3 "$db" 'CREATE TABLE unrelated (id TEXT);'
  run_check --all
  expect_code 2 "$RC" "--all must reject a missing repos table"
  sqlite3 "$db" 'CREATE TABLE repos (working_path TEXT);'
  run_check --all
  expect_code 0 "$RC" "an empty readable inventory should pass"
  [ -z "$OUT" ] || fail "an empty inventory should print nothing: $OUT"
  rm "$db"
  pass "--all distinguishes unreadable databases from an empty inventory"
}

test_database_home_resolution() (
  local rec clone home config mode
  rec=$(make_pair resolved sha256 sha1)
  clone=${rec%%|*}
  home="$clone/nm-home"
  config="$TMP_ROOT/resolver-config"
  mkdir -p "$home" "$config"
  sqlite3 "$home/state.sqlite" "CREATE TABLE repos (working_path TEXT);
    INSERT INTO repos VALUES ('$clone');
    CREATE TABLE runs (repo_id TEXT);
    INSERT INTO runs VALUES ('gate');"
  cat > "$config/resolve" <<'RESOLVER'
#!/usr/bin/env bash
printf '%s\n' "$1/nm-home"
RESOLVER
  chmod +x "$config/resolve"
  printf '%s\n' "$config/resolve" > "$config/nm-home-resolver"
  export FM_CONFIG_OVERRIDE="$config"
  cd "$clone" || exit 1
  for mode in relative resolver; do
    if [ "$mode" = relative ]; then
      export NM_HOME=nm-home
    else
      unset NM_HOME
    fi
    run_check --all
    expect_code 1 "$RC" "$mode home should supply the inventory"
    assert_contains "$OUT" "$clone: no-mistakes gate object-format mismatch" "$mode inventory was not read"
    assert_contains "$OUT" "1 recorded run(s)" "$mode runs were not read in --all"
    cd "$TMP_ROOT" || exit 1
    run_check "$clone"
    expect_code 1 "$RC" "$mode clone should still report drift"
    assert_contains "$OUT" "1 recorded run(s)" "$mode runs must resolve from the clone"
    cd "$clone" || exit 1
  done
  pass "inventory and run warnings use relative and resolver-selected homes"
)

# The spawn refusal: a no-mistakes ship behind a drifted gate stops before any
# worker, record, or backlog move exists.
test_spawn_refuses_a_drifted_gate() {
  local rec clone id home fakebin out status
  rec=$(make_pair spawn sha256 sha1)
  clone=${rec%%|*}
  id='gate-drift-spawn'
  home="$TMP_ROOT/spawn-home"
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"
  fakebin=$(make_spawn_fakebin "$TMP_ROOT/spawn-fake")
  out=$(fm_test_run_spawn "$home" "$TMP_ROOT/spawn-pool" "$fakebin" \
    "$id" "$clone" --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "spawn should refuse a drifted gate"
  assert_contains "$out" "spawn refused" "the refusal was not stated"
  assert_contains "$out" "object-format mismatch" "the check's line was not relayed"
  [ ! -e "$home/state/$id.meta" ] || fail "a refused spawn must leave no task record"
  pass "spawn refuses a no-mistakes ship behind a drifted gate"
}

test_matching_sha1_gate_is_clean
test_trailing_dot_git_on_origin_is_not_drift
test_sha256_clone_behind_sha1_gate_is_reported
test_recorded_runs_are_called_out_in_the_remedy
test_origin_drift_is_reported
test_missing_hooks_are_reported_one_per_line
test_gate_remote_to_missing_path_is_reported
test_clone_without_gate_remote_is_out_of_scope
test_all_walks_registered_clones_read_only
test_all_skips_repos_it_cannot_check
test_all_reports_database_read_failures
test_database_home_resolution
test_spawn_refuses_a_drifted_gate

echo "# all fm-nm-gate-check tests passed"
