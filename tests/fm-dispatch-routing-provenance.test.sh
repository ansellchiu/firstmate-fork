#!/usr/bin/env bash
# End-to-end behavior tests for dispatch routing provenance, freshness,
# inheritance receipts, manual selection with typed resolution off, catalog
# non-sufficiency, and adapter effective-model verification.
#
# Drives the real entry points only (bin/fm-dispatch-resolve.sh,
# bin/fm-spawn.sh, bin/fm-config-inherit-lib.sh, bin/fm-remote-inherit.sh,
# bin/fm-bootstrap.sh) against isolated temporary homes, fake tmux, fake curl,
# fake quota-axi, and synthetic profile fixtures. Never reads or modifies any
# live Firstmate home or network service.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$ROOT/bin/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-dispatch-provenance-lib.sh
. "$ROOT/bin/fm-dispatch-provenance-lib.sh"

RESOLVE="$ROOT/bin/fm-dispatch-resolve.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
REMOTE_INHERIT="$ROOT/bin/fm-remote-inherit.sh"
TMP_ROOT=$(fm_test_tmproot fm-dispatch-routing-provenance)
unset TYPESAFE_API_KEY OPENROUTER_API_KEY OPENAI_API_KEY FM_DISPATCH_PROVIDER FM_DISPATCH_MODEL
unset FM_DISPATCH_BASE_URL FM_DISPATCH_API_KEY TYPESAFE_BASE LAVISH_AXI_HOST

# Synthetic policy revisions modeling the upgrade from V1 (strong=Opus 5.5) to
# V2 (strong=Opus 5.6), with Sonnet 5.5 intentionally retained as workhorse.
V1_RULES='{"rules":[{"when":"Complex architecture or hard debugging.","use":{"harness":"claude","model":"claude-opus-5.5","effort":"medium"}},{"when":"Routine implementation workhorse.","use":{"harness":"claude","model":"claude-sonnet-5.5","effort":"medium"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}'
V2_RULES='{"rules":[{"when":"Complex architecture or hard debugging.","use":{"harness":"claude","model":"claude-opus-5.6","effort":"medium"}},{"when":"Routine implementation workhorse.","use":{"harness":"claude","model":"claude-sonnet-5.5","effort":"medium"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}'

make_provenance_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$dir")
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -k ]; then shift 2; fi
shift
exec "$@"
SH
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
set -u
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    -H|-X|--max-time|--data-binary) shift 2 ;;
    -sS|--globoff) shift ;;
    *) shift ;;
  esac
done
cat >/dev/null || true
cp "${FAKE_CURL_RESPONSE:?}" "$out"
printf '%s' "${FAKE_CURL_HTTP:-200}"
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{
  "schemaVersion": 6,
  "providers": [
    {
      "provider": "claude",
      "accountKey": "default",
      "quotaSemantics": {
        "status": "known",
        "effectiveAvailability": [
          {
            "scope": "all_models",
            "status": "known",
            "effectivePercentRemaining": 80,
            "runway": {"status": "through_reset"},
            "selection": {"spendPriority": 0.5}
          }
        ]
      }
    },
    {
      "provider": "codex",
      "accountKey": "default",
      "quotaSemantics": {
        "status": "known",
        "effectiveAvailability": [
          {
            "scope": "all_models",
            "status": "known",
            "effectivePercentRemaining": 75,
            "runway": {"status": "through_reset"},
            "selection": {"spendPriority": 0.3}
          }
        ]
      }
    }
  ]
}
JSON
SH
  cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = models ]; then
  # Both the stale old model and the new approved model remain supported in the
  # catalog, proving catalog support alone does not satisfy routing authority.
  printf '%s\t%s\n' 'agy-opus-5.5' 'Opus 5.5 (Still Supported)'
  printf '%s\t%s\n' 'agy-opus-5.6' 'Opus 5.6 (Approved)'
  printf '%s\t%s\n' 'agy-sonnet-5.5' 'Sonnet 5.5 (Workhorse)'
  exit 0
fi
exit 0
SH
  cat > "$fakebin/abacusai" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf 'Abacus.AI CLI version 2.10.23\n'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/timeout" "$fakebin/curl" "$fakebin/quota-axi" "$fakebin/agy" "$fakebin/abacusai"
  printf '%s\n' "$fakebin"
}

write_choice_response() { # <path> <choice>
  cat > "$1" <<JSON
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"$2","confidence":0.94,"probabilities":{"rule_1":0.94,"rule_2":0.04,"default":0.02}}},"usage":{"input_tokens":100,"output_tokens":12}}
JSON
}

write_ship_brief() { # <home> <id>
  local home=$1 id=$2
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<MD
# Task
## Captain's intent
Repair the dispatch routing check.

## Firstmate spec
Verify routing provenance end to end.

# Setup
1. Create branch \`fm/$id\`.

# Definition of done
Delivery contract: mode=no-mistakes
Ship branch: fm/$id
MD
}

run_resolve() { # <home> <fakebin> <args...>
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_STATE_OVERRIDE="$home/state" \
    "$RESOLVE" "$@"
}

run_ship() { # <home> <wt> <fakebin> <launchlog> <id> <proj> [extra...]
  local home=$1 wt=$2 fakebin=$3 launchlog=$4 id=$5 proj=$6
  shift 6
  : > "$launchlog"
  CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$launchlog" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off "$@"
}

# --- 1. Stale clear selection after V1 -> V2 config change -------------------
test_stale_clear_refused_after_config_change() {
  local dir="$TMP_ROOT/stale-clear" home="$TMP_ROOT/stale-clear/home" proj="$TMP_ROOT/stale-clear/proj"
  local wt="$TMP_ROOT/stale-clear/wt" launch="$TMP_ROOT/stale-clear/launch.log" resp="$TMP_ROOT/stale-clear/resp.json"
  local fakebin v1_sha v2_sha out rc
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" wt-stale-clear
  write_choice_response "$resp" rule_1

  printf '%s\n' "$V1_RULES" > "$home/config/crew-dispatch.json"
  v1_sha=$(fm_dispatch_sha256 "$home/config/crew-dispatch.json")
  write_ship_brief "$home" t-v1-ok
  FAKE_CURL_RESPONSE="$resp" TYPESAFE_API_KEY=test-key \
    run_resolve "$home" "$fakebin" "$home/data/t-v1-ok/brief.md" --project demo >/dev/null 2>&1
  assert_equals "$v1_sha" "$(jq -r .rules_sha256 "$home/data/t-v1-ok/dispatch-resolution.json")" \
    "resolver did not bind dispatch-resolution.json to V1 rules_sha256"
  assert_equals "local" "$(jq -r .routing_authority "$home/data/t-v1-ok/dispatch-resolution.json")" \
    "resolver did not record local routing_authority"

  # Under V1, the matching launch succeeds and records provenance + unverified effective model.
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-v1-ok "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "V1 matching clear launch should succeed: $out"
  assert_grep "dispatch_rules_sha256=$v1_sha" "$home/state/t-v1-ok.meta" "meta missing V1 rules sha"
  assert_grep "dispatch_match=clear" "$home/state/t-v1-ok.meta" "meta missing dispatch_match=clear"
  assert_grep "launch_model_arg=claude-opus-5.5" "$home/state/t-v1-ok.meta" "meta missing launch_model_arg"
  assert_grep "effective_model_status=unverified" "$home/state/t-v1-ok.meta" "claude launch must explicitly mark effective_model_status=unverified"

  # Now prepare a second task under V1, then advance config to V2 before spawn.
  write_ship_brief "$home" t-stale
  FAKE_CURL_RESPONSE="$resp" TYPESAFE_API_KEY=test-key \
    run_resolve "$home" "$fakebin" "$home/data/t-stale/brief.md" --project demo >/dev/null 2>&1
  printf '%s\n' "$V2_RULES" > "$home/config/crew-dispatch.json"
  v2_sha=$(fm_dispatch_sha256 "$home/config/crew-dispatch.json")

  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-stale "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "stale V1 clear selection must be refused after V2 config change"
  assert_contains "$out" "is stale (recorded routing sha256:${v1_sha:0:12}, current config/crew-dispatch.json is sha256:${v2_sha:0:12})" \
    "stale refusal did not report both V1 and V2 hashes: $out"
  assert_absent "$home/state/t-stale.meta" "stale refusal must not publish task meta"
  assert_equals '' "$(cat "$launch")" "stale refusal must not launch a worker"

  # Even with --dispatch-override, a stale resolution record must be re-resolved against V2 first.
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-stale "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium \
    --dispatch-override "legacy override against stale record" 2>&1); rc=$?
  expect_code 1 "$rc" "override against stale resolution must still refuse until re-resolved"
  assert_contains "$out" "is stale" "stale override refusal did not explain staleness: $out"

  # Re-resolve under V2: selects claude-opus-5.6 and launches cleanly.
  FAKE_CURL_RESPONSE="$resp" TYPESAFE_API_KEY=test-key \
    run_resolve "$home" "$fakebin" "$home/data/t-stale/brief.md" --project demo >/dev/null 2>&1
  assert_equals "$v2_sha" "$(jq -r .rules_sha256 "$home/data/t-stale/dispatch-resolution.json")" \
    "re-resolved record did not update rules_sha256 to V2"
  assert_equals "claude-opus-5.6" "$(jq -r .profile.model "$home/data/t-stale/dispatch-resolution.json")" \
    "re-resolved V2 record did not select claude-opus-5.6"
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-stale "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "V2 re-resolved launch should succeed: $out"
  assert_grep "dispatch_rules_sha256=$v2_sha" "$home/state/t-stale.meta" "meta missing V2 rules sha"
  assert_grep "launch_model_arg=claude-opus-5.6" "$home/state/t-stale.meta" "meta missing V2 launch_model_arg"
  pass "stale clear selection refused after config change; re-resolve under V2 succeeds with full provenance"
}

# --- 2. Manual selection with typed resolution OFF, holdback, & exception ----
test_manual_selection_typed_off_holdback_and_exception() {
  local dir="$TMP_ROOT/typed-off" home="$TMP_ROOT/typed-off/home" proj="$TMP_ROOT/typed-off/proj"
  local wt="$TMP_ROOT/typed-off/wt" launch="$TMP_ROOT/typed-off/launch.log" fakebin v2_sha out rc
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" wt-typed-off
  printf '%s\n' "$V2_RULES" > "$home/config/crew-dispatch.json"
  v2_sha=$(fm_dispatch_sha256 "$home/config/crew-dispatch.json")

  # 2a. Stale model with typed resolution OFF and no override -> REFUSED.
  write_ship_brief "$home" t-off-stale
  run_resolve "$home" "$fakebin" "$home/data/t-off-stale/brief.md" --project demo >/dev/null 2>&1
  assert_equals "off" "$(jq -r .status "$home/data/t-off-stale/dispatch-resolution.json")" "keyless resolve should record off"
  assert_equals "$v2_sha" "$(jq -r .rules_sha256 "$home/data/t-off-stale/dispatch-resolution.json")" "off record must bind V2 rules_sha256"

  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-off-stale "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "stale undeclared model under typed-off must be refused without override"
  assert_contains "$out" "is not declared in active config/crew-dispatch.json" "refusal did not explain policy mismatch: $out"
  assert_absent "$home/state/t-off-stale.meta" "refused typed-off launch must not publish meta"

  # 2b. Raw launch command under active policy with typed resolution OFF -> REFUSED without override.
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-off-stale "$proj" \
    "claude --model claude-opus-5.5 --effort medium" 2>&1); rc=$?
  expect_code 1 "$rc" "raw launch under active routing policy must be refused without override"
  assert_contains "$out" "raw launch command cannot be verified against active config/crew-dispatch.json" \
    "raw launch refusal did not name policy boundary: $out"

  # 2c. Legitimate explicit task-specific exception with typed resolution OFF -> SUCCEEDS.
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-off-stale "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium \
    --dispatch-override "captain authorized opus-5.5 for bisect" 2>&1); rc=$?
  expect_code 0 "$rc" "explicit authorized exception under typed-off should succeed: $out"
  assert_grep "dispatch_status=off" "$home/state/t-off-stale.meta" "meta missing dispatch_status=off"
  assert_grep "dispatch_match=override" "$home/state/t-off-stale.meta" "meta missing dispatch_match=override"
  assert_grep "dispatch_override=captain authorized opus-5.5 for bisect" "$home/state/t-off-stale.meta" "meta missing override reason"
  assert_grep "dispatch_rules_sha256=$v2_sha" "$home/state/t-off-stale.meta" "meta missing V2 sha on exception"

  # 2d. Current approved strong model under typed resolution OFF -> SUCCEEDS.
  write_ship_brief "$home" t-off-current
  run_resolve "$home" "$fakebin" "$home/data/t-off-current/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-off-current "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "current approved model under typed-off should succeed: $out"
  assert_grep "dispatch_match=declared" "$home/state/t-off-current.meta" "meta missing dispatch_match=declared"
  assert_grep "launch_model_arg=claude-opus-5.6" "$home/state/t-off-current.meta" "meta missing launch_model_arg"
  assert_no_grep "dispatch_override=" "$home/state/t-off-current.meta" "declared profile needs no override"

  # 2e. Intentional workhorse holdback (Sonnet 5.5) under typed resolution OFF -> SUCCEEDS.
  write_ship_brief "$home" t-off-holdback
  run_resolve "$home" "$fakebin" "$home/data/t-off-holdback/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-off-holdback "$proj" \
    --harness claude --model claude-sonnet-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "intentional workhorse holdback should succeed without override: $out"
  assert_grep "dispatch_match=declared" "$home/state/t-off-holdback.meta" "holdback must match declared policy"
  assert_grep "launch_model_arg=claude-sonnet-5.5" "$home/state/t-off-holdback.meta" "holdback launch arg not recorded"
  assert_no_grep "dispatch_override=" "$home/state/t-off-holdback.meta" "intentional holdback needs no override"
  pass "typed-off manual selection blocks undeclared stale models and raw commands, preserves holdbacks, and honors explicit exceptions"
}

# --- 3. Supported old model in catalog does NOT pass solely via catalog ------
test_supported_old_model_in_catalog_still_refused() {
  local dir="$TMP_ROOT/catalog" home="$TMP_ROOT/catalog/home" proj="$TMP_ROOT/catalog/proj"
  local wt="$TMP_ROOT/catalog/wt" launch="$TMP_ROOT/catalog/launch.log" fakebin out rc
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" agy
  fm_git_worktree "$proj" "$wt" wt-catalog
  # Policy only declares agy-opus-5.6 and agy-sonnet-5.5, while fake `agy models`
  # still lists agy-opus-5.5 as a supported catalog model.
  printf '%s\n' '{"rules":[{"when":"hard work","use":{"harness":"agy","model":"agy-opus-5.6","effort":"medium"}}],"default":{"harness":"agy","model":"agy-sonnet-5.5","effort":"medium"}}' \
    > "$home/config/crew-dispatch.json"
  # Confirm the fake catalog genuinely lists the old model.
  assert_contains "$("$fakebin/agy" models)" "agy-opus-5.5" "fixture catalog must list the old model"

  write_ship_brief "$home" t-cat-old
  run_resolve "$home" "$fakebin" "$home/data/t-cat-old/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-cat-old "$proj" \
    --harness agy --model agy-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "supported old model still in catalog must not pass routing check"
  assert_contains "$out" "is not declared in active config/crew-dispatch.json" \
    "catalog-supported stale model refusal did not cite routing policy: $out"
  assert_absent "$home/state/t-cat-old.meta" "refused catalog-supported stale model must not publish meta"
  pass "a supported old model still listed in the harness catalog does not pass when omitted from active routing policy"
}

# --- 4. Missing or unknown evidence fails closed -----------------------------
test_missing_or_malformed_routing_evidence_refused() {
  local dir="$TMP_ROOT/missing-ev" home="$TMP_ROOT/missing-ev/home" proj="$TMP_ROOT/missing-ev/proj"
  local wt="$TMP_ROOT/missing-ev/wt" launch="$TMP_ROOT/missing-ev/launch.log" fakebin out rc
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" wt-missing-ev
  printf '%s\n' "$V2_RULES" > "$home/config/crew-dispatch.json"

  write_ship_brief "$home" t-no-sha
  printf '{"task":"t-no-sha","status":"clear","profile":{"harness":"claude","model":"claude-opus-5.6","effort":"medium"}}\n' \
    > "$home/data/t-no-sha/dispatch-resolution.json"
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-no-sha "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "resolution missing rules_sha256 must be refused"
  assert_contains "$out" "is missing routing revision evidence (rules_sha256)" \
    "missing rules_sha256 did not explain missing evidence: $out"

  printf '{"task":"t-no-sha","status":"off","profile":null,"rules_sha256":"not-a-sha"}\n' \
    > "$home/data/t-no-sha/dispatch-resolution.json"
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-no-sha "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "resolution with malformed rules_sha256 must be refused"
  assert_contains "$out" "missing routing revision evidence" \
    "malformed rules_sha256 did not surface explicit refusal: $out"
  pass "missing or malformed routing revision evidence fails closed and is never treated as verified agreement"
}

# --- 5. Partially synchronized local secondmate & remote receipt boundary ----
test_partially_synchronized_secondmate_and_remote_receipt() {
  local dir="$TMP_ROOT/partial-sync" primary="$TMP_ROOT/partial-sync/primary"
  local mate="$TMP_ROOT/partial-sync/mate" remote="$TMP_ROOT/partial-sync/remote"
  local proj="$TMP_ROOT/partial-sync/proj" wt="$TMP_ROOT/partial-sync/wt"
  local launch="$TMP_ROOT/partial-sync/launch.log" fakebin v1_sha v2_sha out rc bytes
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$primary" claude
  fm_test_spawn_home "$mate" claude
  fm_test_spawn_home "$remote" claude
  printf 'mate-local\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$primary" > "$mate/.fm-secondmate-parent"
  printf 'mate-remote\n' > "$remote/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=builder-box\n' > "$remote/.fm-secondmate-parent"
  fm_git_worktree "$proj" "$wt" wt-partial

  # 5a. Primary has V1, mate has NOT received crew-dispatch.json yet -> refused everywhere.
  printf '%s\n' "$V1_RULES" > "$primary/config/crew-dispatch.json"
  write_ship_brief "$mate" t-missing-copy
  out=$(run_resolve "$mate" "$fakebin" "$mate/data/t-missing-copy/brief.md" --project demo 2>&1); rc=$?
  expect_code 2 "$rc" "resolver in secondmate missing primary crew-dispatch.json must exit 2"
  assert_contains "$out" "partially synchronized secondmate home" "resolver did not report partial sync: $out"
  assert_absent "$mate/data/t-missing-copy/dispatch-resolution.json" "refused resolve must write no record"

  out=$(run_ship "$mate" "$wt" "$fakebin" "$launch" t-missing-copy "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "spawn in secondmate missing primary crew-dispatch.json must refuse"
  assert_contains "$out" "partially synchronized secondmate home" "spawn did not report partial sync: $out"

  # 5b. Converge V1 into local mate -> commits generation 1 receipt matching V1.
  propagate_secondmate_inheritance "$primary" "$mate" "$primary/config" "$primary/data" \
    || fail "local inheritance of V1 failed"
  assert_present "$mate/config/.fm-inherit-crew-dispatch.json.generation" "local propagation did not commit dispatch receipt"
  v1_sha=$(fm_dispatch_sha256 "$primary/config/crew-dispatch.json")
  assert_equals "1" "$(sed -n '1p' "$mate/config/.fm-inherit-crew-dispatch.json.generation")" "initial receipt gen should be 1"
  assert_equals "$v1_sha" "$(sed -n '3p' "$mate/config/.fm-inherit-crew-dispatch.json.generation")" "receipt sha should match V1"

  # Write a valid V1 resolution in mate while mate is still synced at V1.
  write_ship_brief "$mate" t-mate-stale
  run_resolve "$mate" "$fakebin" "$mate/data/t-mate-stale/brief.md" --project demo >/dev/null 2>&1
  assert_equals "inherited-local-verified" "$(jq -r .routing_authority "$mate/data/t-mate-stale/dispatch-resolution.json")" \
    "synced local mate should record inherited-local-verified"
  assert_equals "1" "$(jq -r .inherit_generation "$mate/data/t-mate-stale/dispatch-resolution.json")" \
    "synced local mate should record inherit_generation 1"

  # 5c. Primary advances to V2 without pushing to mate -> partial fleet sync!
  printf '%s\n' "$V2_RULES" > "$primary/config/crew-dispatch.json"
  v2_sha=$(fm_dispatch_sha256 "$primary/config/crew-dispatch.json")

  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$mate" FM_CONFIG_OVERRIDE="$mate/config" \
    FM_STATE_OVERRIDE="$mate/state" FM_DATA_OVERRIDE="$mate/data" \
    "$BOOTSTRAP" 2>&1)
  assert_contains "$out" "CREW_DISPATCH: invalid config/crew-dispatch.json - stale secondmate routing copy" \
    "bootstrap did not flag stale secondmate routing copy: $out"

  out=$(run_resolve "$mate" "$fakebin" "$mate/data/t-mate-stale/brief.md" --project demo 2>&1); rc=$?
  expect_code 2 "$rc" "resolver in stale secondmate must exit 2"
  assert_contains "$out" "stale secondmate routing copy" "resolver did not name stale copy: $out"

  # Even if an old V1 record survived, spawn independently detects primary=V2 vs mate=V1.
  printf '{"task":"t-mate-stale","status":"off","profile":null,"rules_sha256":"%s"}\n' "$v1_sha" \
    > "$mate/data/t-mate-stale/dispatch-resolution.json"
  out=$(run_ship "$mate" "$wt" "$fakebin" "$launch" t-mate-stale "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 1 "$rc" "spawn in stale secondmate must refuse even when resolver and launch see the same V1 copy"
  assert_contains "$out" "stale secondmate routing copy" "spawn did not report stale mate vs primary: $out"

  # 5d. Converge V2 into local mate -> receipt advances to gen 2, resolve + spawn succeed.
  propagate_secondmate_inheritance "$primary" "$mate" "$primary/config" "$primary/data" \
    || fail "local inheritance of V2 failed"
  assert_equals "2" "$(sed -n '1p' "$mate/config/.fm-inherit-crew-dispatch.json.generation")" "converged receipt gen should be 2"
  run_resolve "$mate" "$fakebin" "$mate/data/t-mate-stale/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$mate" "$wt" "$fakebin" "$launch" t-mate-stale "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "converged local secondmate should launch V2 cleanly: $out"
  assert_grep "dispatch_authority=inherited-local-verified" "$mate/state/t-mate-stale.meta" "meta missing inherited-local-verified"
  assert_grep "dispatch_inherit_gen=2" "$mate/state/t-mate-stale.meta" "meta missing dispatch_inherit_gen=2"
  assert_grep "dispatch_rules_sha256=$v2_sha" "$mate/state/t-mate-stale.meta" "meta missing V2 sha"

  # 5e. Locally tampered mate copy diverges from its receipt -> refused.
  printf '%s\n' "$V1_RULES" > "$mate/config/crew-dispatch.json"
  out=$(run_resolve "$mate" "$fakebin" "$mate/data/t-mate-stale/brief.md" --project demo 2>&1); rc=$?
  expect_code 2 "$rc" "tampered mate copy must be refused by receipt check"
  assert_contains "$out" "diverges from its inheritance receipt" "tampered copy did not report receipt divergence: $out"

  # 5f. Remote secondmate: unproven local copy without receipt -> refused;
  # valid fm-remote-inherit.sh receipt -> succeeds with inherited-remote-receipt.
  printf '%s\n' "$V2_RULES" > "$remote/config/crew-dispatch.json"
  write_ship_brief "$remote" t-remote
  out=$(run_resolve "$remote" "$fakebin" "$remote/data/t-remote/brief.md" --project demo 2>&1); rc=$?
  expect_code 2 "$rc" "remote secondmate without inheritance receipt must refuse"
  assert_contains "$out" "missing inheritance receipt" "remote refusal did not name missing receipt: $out"

  rm -f "$remote/config/crew-dispatch.json"
  bytes=$(LC_ALL=C wc -c < "$primary/config/crew-dispatch.json" | tr -d '[:space:]')
  FM_HOME="$remote" "$REMOTE_INHERIT" put config/crew-dispatch.json "$bytes" "$v2_sha" 7 \
    < "$primary/config/crew-dispatch.json" >/dev/null
  run_resolve "$remote" "$fakebin" "$remote/data/t-remote/brief.md" --project demo >/dev/null 2>&1
  assert_equals "inherited-remote-receipt" "$(jq -r .routing_authority "$remote/data/t-remote/dispatch-resolution.json")" \
    "remote mate must disclose inherited-remote-receipt residual boundary"
  out=$(run_ship "$remote" "$wt" "$fakebin" "$launch" t-remote "$proj" \
    --harness claude --model claude-opus-5.6 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "remote secondmate with valid inheritance receipt should succeed: $out"
  assert_grep "dispatch_authority=inherited-remote-receipt" "$remote/state/t-remote.meta" "meta missing inherited-remote-receipt"
  assert_grep "dispatch_inherit_gen=7" "$remote/state/t-remote.meta" "meta missing remote inherit gen 7"
  pass "partially synchronized local secondmates fail closed; converged homes and remote receipts carry exact provenance"
}

# --- 6. Manual/default path preserved where no active authority applies ------
test_manual_default_and_relaunch_preserved() {
  local dir="$TMP_ROOT/no-auth" home="$TMP_ROOT/no-auth/home" proj="$TMP_ROOT/no-auth/proj"
  local wt="$TMP_ROOT/no-auth/wt" launch="$TMP_ROOT/no-auth/launch.log" fakebin v1_sha out rc
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" claude
  fm_git_worktree "$proj" "$wt" wt-no-auth

  # 6a. No config/crew-dispatch.json -> default path needs no dispatch-resolution.json.
  write_ship_brief "$home" t-plain
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-plain "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "launch with no active routing policy should succeed: $out"
  assert_no_grep "dispatch_rules_sha256=" "$home/state/t-plain.meta" "absent routing policy must leave default meta clean"

  # 6b. Empty rules file (no declared profiles) -> unconstrained manual path works.
  printf '{"rules":[]}\n' > "$home/config/crew-dispatch.json"
  write_ship_brief "$home" t-empty-rules
  run_resolve "$home" "$fakebin" "$home/data/t-empty-rules/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-empty-rules "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "empty rules file with no declared profiles should keep manual path open: $out"
  assert_grep "dispatch_match=unconstrained" "$home/state/t-empty-rules.meta" "meta missing dispatch_match=unconstrained"

  # 6c. Existing worker launched under V1 keeps its recorded contract on --relaunch after V2 update.
  printf '%s\n' "$V1_RULES" > "$home/config/crew-dispatch.json"
  v1_sha=$(fm_dispatch_sha256 "$home/config/crew-dispatch.json")
  write_ship_brief "$home" t-existing
  run_resolve "$home" "$fakebin" "$home/data/t-existing/brief.md" --project demo >/dev/null 2>&1
  out=$(run_ship "$home" "$wt" "$fakebin" "$launch" t-existing "$proj" \
    --harness claude --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "initial V1 worker launch should succeed: $out"
  printf '%s\n' "$V2_RULES" > "$home/config/crew-dispatch.json"
  # Mark the fake tmux window agent-free so --relaunch can reuse it.
  mv "$fakebin/tmux" "$fakebin/tmux.base"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'#{pane_current_command}'*) printf 'zsh\n'; exit 0 ;;
esac
exec "$(dirname "$0")/tmux.base" "$@"
SH
  chmod +x "$fakebin/tmux"
  printf 'fm-t-existing\n' > "$fakebin/.spawn-window"
  out=$(CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$launch" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" t-existing --relaunch \
    --model claude-opus-5.5 --effort medium 2>&1); rc=$?
  expect_code 0 "$rc" "existing worker relaunch must keep its recorded V1 contract after V2 update: $out"
  assert_grep "dispatch_rules_sha256=$v1_sha" "$home/state/t-existing.meta" "relaunch lost original V1 dispatch contract"
  assert_grep "model=claude-opus-5.5" "$home/state/t-existing.meta" "relaunch changed recorded model"
  pass "manual/default paths without active routing authority and existing worker relaunches stay intact"
}

# --- 7. Adapter effective-model verification & launcher mismatch (abacusai) --
test_adapter_effective_model_match_and_mismatch() {
  local dir="$TMP_ROOT/adapter-verify" home="$TMP_ROOT/adapter-verify/home"
  local proj="$TMP_ROOT/adapter-verify/proj" wt="$TMP_ROOT/adapter-verify/wt"
  local fakebin pane_dir v2_sha out rc rule_pad footer screen_match screen_mismatch
  fakebin=$(make_provenance_fakebin "$dir/fake")
  fm_test_spawn_home "$home" abacusai
  fm_git_worktree "$proj" "$wt" wt-abacus
  printf '%s\n' '{"rules":[{"when":"abacus work","use":{"harness":"abacusai","model":"Opus 5.6 Medium"}}],"default":{"harness":"abacusai","model":"Sonnet 5.5 Medium"}}' \
    > "$home/config/crew-dispatch.json"
  v2_sha=$(fm_dispatch_sha256 "$home/config/crew-dispatch.json")

  # Wrap tmux.base to drive abacusai's viewport status line and busy hook.
  mv "$fakebin/tmux" "$fakebin/tmux.base"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
d=$FM_FAKE_ABACUS_DIR
case "${1:-}" in
  send-keys) : > "$d/launched" ;;
  capture-pane)
    if [ -f "$d/launched" ]; then
      if [ -f "$d/submit" ] && [ -f "$d/settings" ] && [ ! -f "$d/submitted" ]; then
        : > "$d/submitted"
        bash -c "$(jq -r '.hooks.UserPromptSubmit[0].hooks[0].command' "$(cat "$d/settings")")" </dev/null
      fi
      cat "$d/screen"
    fi
    exit 0
    ;;
  kill-window) : > "$d/killed" ;;
esac
exec "$(dirname "$0")/tmux.base" "$@"
SH
  chmod +x "$fakebin/tmux"

  printf -v rule_pad '%*s' 80 ''
  rule_pad=${rule_pad// /─}
  footer="${rule_pad}"$'\n'"⚠ unsupervised mode (shift+tab to cycle)"
  screen_match=$(printf '%s\n' ' ↑ Scripting... 2s (esc/ctrl+c to interrupt)' \
    "$rule_pad Opus 5.6 Medium • /work/project" '❯ enter to queue · ctrl+x ctrl+s to steer' "$footer")
  screen_mismatch=$(printf '%s\n' ' ↑ Scripting... 2s (esc/ctrl+c to interrupt)' \
    "$rule_pad Opus 5.5 Medium • /work/project" '❯ enter to queue · ctrl+x ctrl+s to steer' "$footer")

  # 7a. Launcher mismatch: policy + CLI request Opus 5.6 Medium, adapter runs Opus 5.5 Medium -> REFUSED.
  pane_dir="$dir/pane-mismatch"
  mkdir -p "$pane_dir"
  printf '%s\n' "$screen_mismatch" > "$pane_dir/screen"
  printf '%s\n' "$home/state/ab-mismatch.abacusai-settings.json" > "$pane_dir/settings"
  : > "$pane_dir/submit"
  fm_test_spawn_brief "$home" ab-mismatch
  run_resolve "$home" "$fakebin" "$home/data/ab-mismatch/brief.md" --project demo >/dev/null 2>&1
  out=$(FM_FAKE_ABACUS_DIR="$pane_dir" FM_FAKE_LAUNCH_LOG="$dir/mismatch.launch" \
    FM_ABACUSAI_READY_POLLS=3 FM_ABACUSAI_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" ab-mismatch "$proj" --scout \
    --harness abacusai --model "Opus 5.6 Medium" 2>&1); rc=$?
  expect_code 1 "$rc" "adapter status-line mismatch must refuse the launch"
  assert_contains "$out" "names 'Opus 5.5 Medium', not the pinned --model 'Opus 5.6 Medium'" \
    "mismatch refusal did not name both effective and requested models: $out"
  assert_present "$pane_dir/killed" "mismatched adapter pane must be closed"
  assert_absent "$home/state/ab-mismatch.meta" "mismatched launch must not leave a task record"

  # 7b. Verified match: end-to-end chain from V2 routing -> launch arg -> proven effective_model.
  pane_dir="$dir/pane-match"
  mkdir -p "$pane_dir"
  printf '%s\n' "$screen_match" > "$pane_dir/screen"
  printf '%s\n' "$home/state/ab-ok.abacusai-settings.json" > "$pane_dir/settings"
  : > "$pane_dir/submit"
  fm_test_spawn_brief "$home" ab-ok
  run_resolve "$home" "$fakebin" "$home/data/ab-ok/brief.md" --project demo >/dev/null 2>&1
  out=$(FM_FAKE_ABACUS_DIR="$pane_dir" FM_FAKE_LAUNCH_LOG="$dir/ok.launch" \
    FM_ABACUSAI_READY_POLLS=3 FM_ABACUSAI_POLL_INTERVAL=0 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" ab-ok "$proj" --scout \
    --harness abacusai --model "Opus 5.6 Medium" 2>&1); rc=$?
  expect_code 0 "$rc" "verified abacusai launch should succeed: $out"
  assert_grep "dispatch_rules_sha256=$v2_sha" "$home/state/ab-ok.meta" "meta missing routing sha"
  assert_grep "dispatch_match=declared" "$home/state/ab-ok.meta" "meta missing dispatch_match=declared"
  assert_grep "launch_model_arg=Opus 5.6 Medium" "$home/state/ab-ok.meta" "meta missing launch_model_arg"
  assert_grep "effective_model=Opus 5.6 Medium" "$home/state/ab-ok.meta" "meta missing verified effective_model"
  assert_grep "effective_model_status=verified:abacusai-status-line" "$home/state/ab-ok.meta" \
    "meta missing verified:abacusai-status-line"
  pass "adapter effective-model readback refuses launcher mismatch and records the verified effective model on match"
}

test_stale_clear_refused_after_config_change
test_manual_selection_typed_off_holdback_and_exception
test_supported_old_model_in_catalog_still_refused
test_missing_or_malformed_routing_evidence_refused
test_partially_synchronized_secondmate_and_remote_receipt
test_manual_default_and_relaunch_preserved
test_adapter_effective_model_match_and_mismatch
printf '# all fm-dispatch-routing-provenance tests passed\n'
