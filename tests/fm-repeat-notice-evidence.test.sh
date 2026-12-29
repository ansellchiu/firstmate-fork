#!/usr/bin/env bash
# Tests for the pre-decision repeat-notice evidence recorded beside a
# supervision outcome: the snapshot owner (bin/fm-repeat-notice-evidence.sh),
# its row in the outcome store (bin/fm-branch-outcome.sh append
# --pre-decision), and the report entry point that carries it
# (bin/fm-branch-report.sh). The host-level decision-time proof lives in
# tests/fm-supervision-host.test.sh. All evidence here is synthetic.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-repeat-notice-evidence)
EVIDENCE="$ROOT/bin/fm-repeat-notice-evidence.sh"
OUTCOME="$ROOT/bin/fm-branch-outcome.sh"
REPORT="$ROOT/bin/fm-branch-report.sh"
HEAD_A=$(printf 'a%.0s' $(seq 40))
EMPTY_HASH=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
SHAPE='^\{"active_pid_set_hash":(null|"[0-9a-f]{64}"),"pr_head_sha":(null|"[0-9a-f]{40}"),"wait_expiry_epoch":(null|[0-9]+)\}$'

new_home() {  # <name> -> home dir with state/
  local h="$TMP_ROOT/$1"
  mkdir -p "$h/state"
  printf '%s' "$h"
}

snapshot() {  # <home> <task> [extra env...]
  local home=$1 task=$2
  shift 2
  env "$@" FM_HOME="$home" bash "$EVIDENCE" snapshot "$task"
}

# A fake lsof listing the pids named in $FAKE_LSOF_PIDS (one per line, in the
# given order, repeats allowed) as cwd entries under $FAKE_LSOF_DIR.
make_fake_lsof() {  # <fakebin>
  mkdir -p "$1"
  cat > "$1/lsof" <<'SH'
#!/usr/bin/env bash
[ "${FAKE_LSOF_FAIL:-0}" != 1 ] || exit 1
while IFS= read -r pid; do
  [ -n "$pid" ] || continue
  printf 'p%s\nfcwd\nn%s\n' "$pid" "$FAKE_LSOF_DIR"
done < "$FAKE_LSOF_PIDS"
SH
  chmod +x "$1/lsof"
}

test_snapshot_reads_only_local_recorded_values() {
  local home out
  home=$(new_home fields)
  printf 'kind=ship\npr_head=%s\n' "$HEAD_A" > "$home/state/t1.meta"
  printf 'paused [wait=job] [at=1]: waiting until 2030-01-01T00:00Z\n' > "$home/state/t1.status"
  out=$(snapshot "$home" t1) || fail "snapshot exited nonzero"
  printf '%s' "$out" | grep -Eq "$SHAPE" || fail "snapshot has the wrong shape: $out"
  printf '%s' "$out" | jq -e --arg h "$HEAD_A" '.pr_head_sha == $h and .wait_expiry_epoch == 1893456000 and .active_pid_set_hash == null' >/dev/null \
    || fail "snapshot values were wrong: $out"

  # Unverifiable inputs become explicit nulls, never guesses.
  printf 'kind=ship\npr_head=not-a-sha\n' > "$home/state/t1.meta"
  printf 'working [at=1]: no wait here, until 2030-01-01T00:00Z\n' > "$home/state/t1.status"
  out=$(snapshot "$home" t1) || fail "snapshot exited nonzero for bad inputs"
  [ "$out" = '{"active_pid_set_hash":null,"pr_head_sha":null,"wait_expiry_epoch":null}' ] || fail "bad inputs were not null: $out"
  out=$(snapshot "$home" no-such-task) || fail "snapshot exited nonzero for a missing task"
  [ "$out" = '{"active_pid_set_hash":null,"pr_head_sha":null,"wait_expiry_epoch":null}' ] || fail "missing task was not null: $out"
  out=$(snapshot "$home" '../evil') || fail "snapshot exited nonzero for an invalid id"
  [ "$out" = '{"active_pid_set_hash":null,"pr_head_sha":null,"wait_expiry_epoch":null}' ] || fail "invalid id was not null: $out"
  # An unreadable record is a null, not a failure.
  rm -f "$home/state/t1.meta"
  mkdir "$home/state/t1.meta"
  out=$(snapshot "$home" t1) || fail "snapshot exited nonzero for an unreadable record"
  printf '%s' "$out" | grep -Eq "$SHAPE" || fail "unreadable record broke the shape: $out"
  pass "evidence: snapshot reads only recorded values and nulls everything unverifiable"
}

test_pid_set_hash_is_canonical_and_distinguishes_empty_from_unavailable() {
  local home wt fakebin out_a out_b out_c out_empty out_fail pid1 pid2 pid3
  home=$(new_home pids)
  wt="$TMP_ROOT/pids-wt"
  mkdir -p "$wt"
  printf 'kind=ship\nworktree=%s\ntasktmp=\n' "$wt" > "$home/state/t1.meta"
  fakebin="$TMP_ROOT/pids-fakebin"
  make_fake_lsof "$fakebin"
  sleep 60 & pid1=$!
  sleep 60 & pid2=$!
  sleep 60 & pid3=$!
  # shellcheck disable=SC2064 # expand the pids now, deliberately
  trap "kill $pid1 $pid2 $pid3 2>/dev/null || true" EXIT
  export FAKE_LSOF_DIR="$wt" FAKE_LSOF_PIDS="$TMP_ROOT/pids-list"
  printf '%s\n%s\n' "$pid1" "$pid2" > "$FAKE_LSOF_PIDS"
  out_a=$(snapshot "$home" t1 PATH="$fakebin:$PATH") || fail "snapshot a failed"
  # Reordered and duplicated input is the same set.
  printf '%s\n%s\n%s\n%s\n' "$pid2" "$pid1" "$pid2" "$pid1" > "$FAKE_LSOF_PIDS"
  out_b=$(snapshot "$home" t1 PATH="$fakebin:$PATH") || fail "snapshot b failed"
  [ "$out_a" = "$out_b" ] || fail "the hash depends on order or duplicates: $out_a vs $out_b"
  printf '%s' "$out_a" | jq -e '.active_pid_set_hash | test("^[0-9a-f]{64}$")' >/dev/null || fail "no hash for a live set: $out_a"
  # A different set differs.
  printf '%s\n%s\n%s\n' "$pid1" "$pid2" "$pid3" > "$FAKE_LSOF_PIDS"
  out_c=$(snapshot "$home" t1 PATH="$fakebin:$PATH") || fail "snapshot c failed"
  [ "$out_a" != "$out_c" ] || fail "a different pid set produced the same hash"
  # Raw pids and identities never appear in the output.
  case "$out_a$out_c" in *"$pid1"*|*"$pid2"*) fail "raw pid leaked into the snapshot" ;; esac
  # A genuinely observed empty set is a hash; an unavailable scan is null.
  : > "$FAKE_LSOF_PIDS"
  out_empty=$(snapshot "$home" t1 PATH="$fakebin:$PATH") || fail "empty snapshot failed"
  printf '%s' "$out_empty" | jq -e --arg h "$EMPTY_HASH" '.active_pid_set_hash == $h' >/dev/null || fail "empty set was not the empty hash: $out_empty"
  out_fail=$(snapshot "$home" t1 PATH="$fakebin:$PATH" FAKE_LSOF_FAIL=1) || fail "failed-scan snapshot failed"
  printf '%s' "$out_fail" | jq -e '.active_pid_set_hash == null' >/dev/null || fail "a failed scan was not null: $out_fail"
  # No local task directory means no evidence, not an empty set.
  printf 'kind=ship\nworktree=%s/missing\n' "$TMP_ROOT" > "$home/state/t1.meta"
  out_fail=$(snapshot "$home" t1 PATH="$fakebin:$PATH") || fail "no-directory snapshot failed"
  printf '%s' "$out_fail" | jq -e '.active_pid_set_hash == null' >/dev/null || fail "a missing directory was not null: $out_fail"
  kill "$pid1" "$pid2" "$pid3" 2>/dev/null || true
  trap - EXIT
  pass "evidence: pid-set hash is canonical; observed-empty differs from unavailable"
}

test_outcome_store_keeps_old_rows_and_validates_new_ones() {
  local home snap seq row
  home=$(new_home store)
  printf '%s\n' \
    '{"seq":1,"epoch":1,"task":"old","wake":"w","verdict":"routine","summary":"legacy"}' \
    '{"seq":2,"epoch":2,"task":"old","wake":"w","verdict":"routine","summary":"silent legacy","silent":true}' \
    '{"seq":3,"epoch":3,"task":"old","wake":"w","verdict":"captain","summary":"with status","silent":false,"statusEndpoint":0,"statusIdent":"-"}' \
    > "$home/state/branch-outcomes.jsonl"
  snap='{"active_pid_set_hash":null,"pr_head_sha":"'$HEAD_A'","wait_expiry_epoch":null}'
  seq=$(FM_HOME="$home" bash "$OUTCOME" append --task new --verdict routine --summary with --pre-decision "$snap") \
    || fail "append with a snapshot failed beside legacy rows"
  [ "$seq" = 4 ] || fail "unexpected sequence $seq"
  seq=$(FM_HOME="$home" bash "$OUTCOME" append --task new --verdict routine --summary without) || fail "append without a snapshot failed"
  row=$(sed -n 5p "$home/state/branch-outcomes.jsonl")
  printf '%s' "$row" | jq -e 'has("pr_head_sha") | not' >/dev/null || fail "a row without a snapshot grew evidence fields: $row"
  row=$(sed -n 4p "$home/state/branch-outcomes.jsonl")
  printf '%s' "$row" | jq -e --arg h "$HEAD_A" '.active_pid_set_hash == null and .pr_head_sha == $h and .wait_expiry_epoch == null' >/dev/null \
    || fail "explicit nulls were not kept: $row"
  FM_HOME="$home" bash "$OUTCOME" list >/dev/null || fail "the mixed store no longer validates"
  FM_HOME="$home" bash "$OUTCOME" unread | wc -l | grep -q 5 || fail "readers lost rows"
  FM_HOME="$home" bash "$OUTCOME" present >/dev/null || fail "present failed on the mixed store"
  pass "evidence: legacy rows still read and new rows carry explicit nulls"
}

test_malformed_snapshot_is_dropped_without_refusing_the_outcome() {
  local home bad seq
  home=$(new_home malformed)
  for bad in 'not json' '{"bad":1}' '{"active_pid_set_hash":"xyz","pr_head_sha":null,"wait_expiry_epoch":null}' \
    '{"active_pid_set_hash":null,"pr_head_sha":null,"wait_expiry_epoch":-1}' \
    '{"active_pid_set_hash":null,"pr_head_sha":null,"wait_expiry_epoch":null,"extra":"/proc/1/environ"}'; do
    seq=$(FM_HOME="$home" bash "$OUTCOME" append --task t --verdict routine --summary s --pre-decision "$bad" 2>/dev/null) \
      || fail "a malformed snapshot refused the outcome: $bad"
    [ -n "$seq" ] || fail "no sequence for $bad"
  done
  jq -e 'has("pr_head_sha") | not' "$home/state/branch-outcomes.jsonl" >/dev/null || fail "a malformed snapshot reached the store"
  FM_HOME="$home" bash "$OUTCOME" list >/dev/null || fail "store invalid after malformed snapshots"
  pass "evidence: a malformed snapshot is dropped and the outcome still lands"
}

test_report_carries_the_frozen_snapshot_and_survives_its_absence() {
  local home turn head_b
  home=$(new_home report)
  turn=t.1
  head_b=$(printf 'b%.0s' $(seq 40))
  printf 'kind=ship\npr_head=%s\n' "$head_b" > "$home/state/demo.meta"
  printf 'turn=%s\nrows=1\ntasks=demo other\nunscoped=0\nwake=signal: demo.status\nposture=attended\npredecision=demo {"active_pid_set_hash":null,"pr_head_sha":"%s","wait_expiry_epoch":7}\npredecision=other not-json\n' \
    "$turn" "$HEAD_A" > "$home/state/.supervision-host-turn"
  # Live metadata now differs from the frozen line; the row must carry the frozen one.
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=$turn bash "$REPORT" --task demo --verdict routine --summary 'handled demo' >/dev/null \
    || fail "report with a frozen snapshot failed"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_BRANCH_REPORT_TURN=$turn bash "$REPORT" --task other --verdict routine --summary 'handled other' >/dev/null \
    || fail "a malformed frozen snapshot broke the report"
  jq -se --arg a "$HEAD_A" '.[0].pr_head_sha == $a and .[0].wait_expiry_epoch == 7 and (.[1] | has("pr_head_sha") | not)' "$home/state/branch-outcomes.jsonl" >/dev/null \
    || fail "rows did not carry the frozen evidence: $(cat "$home/state/branch-outcomes.jsonl")"
  [ "$(wc -l < "$home/state/.supervision-host-receipts" | tr -d ' ')" = 2 ] || fail "host receipts were not written for both reports"
  pass "evidence: report stores the frozen snapshot and tolerates a missing or bad one"
}

fm_test_run \
  test_snapshot_reads_only_local_recorded_values \
  test_pid_set_hash_is_canonical_and_distinguishes_empty_from_unavailable \
  test_outcome_store_keeps_old_rows_and_validates_new_ones \
  test_malformed_snapshot_is_dropped_without_refusing_the_outcome \
  test_report_carries_the_frozen_snapshot_and_survives_its_absence
