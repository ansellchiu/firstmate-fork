#!/usr/bin/env bash
# Behavioral tests for bin/fm-procevent-quota.sh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
BIN="$FM_ROOT/bin"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-procevent-quota.XXXXXX")
FAKEBIN="$LAB/fakebin"
NO_QUOTA_BIN="$LAB/no-quota-bin"
COUNT="$LAB/count"
VERSION_COUNT="$LAB/version-count"

cleanup() { rm -rf "$LAB"; }
trap cleanup EXIT
mkdir -p "$FAKEBIN" "$NO_QUOTA_BIN"
for command_name in dirname jq mkdir sleep; do
  ln -s "$(command -v "$command_name")" "$NO_QUOTA_BIN/$command_name"
done

cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  vcount=0
  [ -z "${QUOTA_AXI_VERSION_COUNT:-}" ] || [ ! -f "$QUOTA_AXI_VERSION_COUNT" ] || read -r vcount < "$QUOTA_AXI_VERSION_COUNT"
  vcount=$((vcount + 1))
  [ -z "${QUOTA_AXI_VERSION_COUNT:-}" ] || printf '%s\n' "$vcount" > "$QUOTA_AXI_VERSION_COUNT"
  if [ -n "${QUOTA_AXI_VERSION_OK_COUNT:-}" ] && [ "$vcount" -gt "$QUOTA_AXI_VERSION_OK_COUNT" ]; then
    case "${QUOTA_AXI_VERSION_LATER:-fail}" in
      slow) sleep 10 ;;
      *) exit 42 ;;
    esac
  fi
  if [ "${QUOTA_AXI_SLOW_VERSION:-0}" = 1 ]; then
    sleep 10
  fi
  if [ "${QUOTA_AXI_VERSION_FAIL:-0}" = 1 ]; then
    exit 42
  fi
  printf 'quota-axi %s\n' "${QUOTA_AXI_VERSION:-0.1.51}"
  exit 0
fi
# Record non---version invocations and enforce optional provider scoping.
[ -z "${QUOTA_AXI_ARGV_LOG:-}" ] || printf '%s\n' "$*" >> "$QUOTA_AXI_ARGV_LOG"
req_provider=''
saw_json=0
while [ $# -gt 0 ]; do
  case "$1" in
    --json) saw_json=1; shift ;;
    --provider) [ -n "${2:-}" ] || exit 2; req_provider=$2; shift 2 ;;
    --provider=*) req_provider=${1#--provider=}; [ -n "$req_provider" ] || exit 2; shift ;;
    *) exit 2 ;;
  esac
done
[ "$saw_json" = 1 ] || exit 2
if [ "${QUOTA_AXI_FORBID_UNSCOPED:-0}" = 1 ] && [ -z "$req_provider" ]; then
  exit 99
fi
if [ -n "${QUOTA_AXI_FORBID_PROVIDER:-}" ] && [ "$req_provider" = "$QUOTA_AXI_FORBID_PROVIDER" ]; then
  exit 99
fi
filter_snapshot() {
  if [ -n "$req_provider" ]; then
    jq -c --arg p "$req_provider" '.providers |= map(select(.provider == $p))'
  else
    cat
  fi
}
emit_json() {
  filter_snapshot
}
case "${QUOTA_AXI_MALFORMED:-}" in
  schema)
    printf '{"schemaVersion":4,"providers":[]}\n'
    exit 0
    ;;
  duplicate)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}},{"provider":"codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}\n'
    exit 0
    ;;
  types)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":"0","runway":{"status":"through_reset"}}]}}]}\n'
    exit 0
    ;;
  range)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":150,"runway":{"status":"through_reset"}}]}}]}\n'
    exit 0
    ;;
  runway)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":50,"runway":{"status":"invalid"}}]}}]}\n'
    exit 0
    ;;
  availability)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"typo","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"}},{"scope":"model:codex_bengalfox","status":"known","effectivePercentRemaining":50,"runway":{"status":"through_reset"}}]}}]}\n'
    exit 0
    ;;
  known-empty)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[]}}]}\n'
    exit 0
    ;;
  semantics-mismatch)
    printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":50,"runway":{"status":"through_reset"}}]}}]}\n'
    exit 0
    ;;
  identity)
    printf '{"schemaVersion":5,"providers":[{"provider":" codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"}}]}}]}\n'
    exit 0
    ;;
  schema6-keyless)
    printf '{"schemaVersion":6,"providers":[{"provider":"codex","accountKey":"openai-codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}},{"provider":"codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}\n'
    exit 0
    ;;
  schema6-duplicate)
    printf '{"schemaVersion":6,"providers":[{"provider":"codex","accountKey":"openai-codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}},{"provider":"codex","accountKey":"openai-codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}\n'
    exit 0
    ;;
esac
# Schema 6: an expanded provider (codex, two Pi lanes) puts one provider id on
# two rows keyed by accountKey; the schema 5 pair is the same state from an
# older quota-axi that only knows one codex account.
if [ "${QUOTA_AXI_SCHEMA6:-0}" = 1 ]; then
  printf '{"schemaVersion":6,"providers":[{"provider":"codex","accountKey":"openai-codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":3,"runway":{"status":"projected_exhaustion"}}]}},{"provider":"codex","accountKey":"openai-codex-work","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"}}]}},{"provider":"cursor","accountKey":"default","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":5,"runway":{"status":"through_reset"}}]}}]}\n' | filter_snapshot
  exit 0
fi
if [ "${QUOTA_AXI_SCHEMA5_PAIR:-0}" = 1 ]; then
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":3,"runway":{"status":"projected_exhaustion"}}]}},{"provider":"cursor","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":5,"runway":{"status":"through_reset"}}]}}]}\n' | filter_snapshot
  exit 0
fi
if [ "${QUOTA_AXI_EXHAUSTED_DETAIL:-0}" = 1 ]; then
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":10,"runway":{"status":"exhausted_now"}},{"scope":"model:foo","status":"known","effectivePercentRemaining":5,"runway":{"status":"through_reset"}}]}}]}\n' | filter_snapshot
  exit 0
fi
if [ "${QUOTA_AXI_UNKNOWN_EXHAUSTED:-0}" = 1 ]; then
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"unknown","runway":{"status":"exhausted_now"}}]}}]}\n' | filter_snapshot
  exit 0
fi
if [ "${QUOTA_AXI_ALWAYS_SLOW:-0}" = 1 ] && [ "${1:-}" != "--version" ]; then
  sleep 10
fi
count=0
[ ! -f "$QUOTA_AXI_COUNT" ] || read -r count < "$QUOTA_AXI_COUNT"
count=$((count + 1))
printf '%s\n' "$count" > "$QUOTA_AXI_COUNT"
if [ "${QUOTA_AXI_SLOW_FIRST:-0}" = 1 ] && [ "$count" -eq 1 ] && [ "${1:-}" != "--version" ]; then
  sleep 10
fi
# Two immediate JSON failures, then one timeout: wording must not claim three slow reads.
if [ "${QUOTA_AXI_FAIL_THEN_SLOW:-0}" = 1 ] && [ "${1:-}" != "--version" ]; then
  if [ "$count" -le 2 ]; then
    exit 42
  fi
  sleep 10
fi
# Reset-streak sequence: timeouts on 1/2/4/5, healthy on 3, exhausted on 6+.
# Without consecutive_failures=0 after a good read, poll 4 would go terminal.
if [ "${QUOTA_AXI_RESET_STREAK:-0}" = 1 ]; then
  case "$count" in
    1|2|4|5)
      sleep 10
      ;;
    3)
      printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":20,"runway":{"status":"through_reset"}}]}}]}\n'
      exit 0
      ;;
    *)
      printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"}}]}}]}\n'
      exit 0
      ;;
  esac
fi
if [ "${QUOTA_AXI_UNKNOWN_FIRST:-0}" = 1 ] && [ "$count" -eq 1 ]; then
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}\n'
  exit 0
fi
if [ "${QUOTA_AXI_KNOWN_UNKNOWN_FIRST:-0}" = 1 ] && [ "$count" -eq 1 ]; then
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"unknown","runway":{"status":"unknown"}}]}}]}\n'
  exit 0
fi
if [ "${QUOTA_AXI_EMPTY_FIRST:-0}" = 1 ] && [ "$count" -eq 1 ]; then
  printf '{"schemaVersion":5,"providers":[]}\n'
  exit 0
fi
if [ "${QUOTA_AXI_AT_THRESHOLD:-0}" = 1 ]; then
  if [ "$count" -eq 1 ]; then
    remaining=10
  else
    remaining=9
  fi
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":%s,"runway":{"status":"through_reset"}}]}}]}\n' "$remaining"
  exit 0
fi
# After a first timed-out slow read (count already advanced), the next read is
# healthy and the one after that exhausts so the poll can prove it stayed live.
if [ "${QUOTA_AXI_SLOW_FIRST:-0}" = 1 ]; then
  if [ "$count" -eq 2 ]; then
    model_remaining=20
    runway=through_reset
  else
    model_remaining=0
    runway=exhausted_now
  fi
  printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":20,"runway":{"status":"through_reset"}},{"scope":"model:codex_bengalfox","status":"known","effectivePercentRemaining":%s,"runway":{"status":"%s"}}]}}]}\n' "$model_remaining" "$runway"
  exit 0
fi
if [ "${QUOTA_AXI_UNAVAILABLE_THEN_EXHAUSTED:-0}" = 1 ]; then
  # Like real quota-axi, a read whose every requested provider is unavailable
  # prints the snapshot and exits 1.
  if [ "$count" -le 3 ]; then
    printf '{"schemaVersion":5,"providers":[{"provider":"cursor","state":{"status":"unavailable","error":"auth_required"},"quotaSemantics":{"status":"unknown","effectiveAvailability":[]}}]}\n' | filter_snapshot
    [ -n "$req_provider" ] && [ "$req_provider" != cursor ] || exit 1
  else
    printf '{"schemaVersion":5,"providers":[{"provider":"cursor","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":0,"runway":{"status":"exhausted_now"}}]}}]}\n' | filter_snapshot
  fi
  exit 0
fi
if [ "$count" -eq 1 ]; then
  model_remaining=20
  runway=through_reset
else
  model_remaining=0
  runway=exhausted_now
fi
printf '{"schemaVersion":5,"providers":[{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":20,"runway":{"status":"through_reset"}},{"scope":"model:codex_bengalfox","status":"known","effectivePercentRemaining":%s,"runway":{"status":"%s"}}]}},{"provider":"claude","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":50,"runway":{"status":"through_reset"}}]}}]}\n' "$model_remaining" "$runway" | filter_snapshot
SH
chmod +x "$FAKEBIN/quota-axi"

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
ok() { printf 'ok - %s\n' "$1"; }

if help=$("$BIN/fm-procevent-quota.sh" --help 2>&1); then
  fail "help unexpectedly exited zero"
fi
printf '%s\n' "$help" | grep -Fq 'fm-procevent-quota.sh retire [--provider <provider>]' \
  || fail "help omitted the retire usage"
if printf '%s\n' "$help" | grep -Fq 'set -u'; then
  fail "help leaked executable source"
fi
ok "help renders only the complete header"

out=$(QUOTA_AXI_EXHAUSTED_DETAIL=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll)
printf '%s\n' "$out" | grep -qx 'status: exhausted' \
  || fail "default aggregate poll did not report exhaustion"
printf '%s\n' "$out" | grep -qx 'quota: quota' \
  || fail "default aggregate poll did not use the aggregate source"
ok "poll accepts its documented defaults"

# Both timed and untimed polls must scope reads; aggregate polls keep all providers.
for timeout in timed untimed; do
  args_log="$LAB/args-$timeout"
  timeout_args=()
  [ "$timeout" = untimed ] || timeout_args=(--timeout 1)
  out=$(QUOTA_AXI_ARGV_LOG="$args_log" QUOTA_AXI_COUNT="$args_log.count" PATH="$FAKEBIN:$PATH" \
    "$BIN/fm-procevent-quota.sh" poll --provider claude ${timeout_args[@]+"${timeout_args[@]}"} --threshold 100)
  printf '%s\n' "$out" | grep -qx 'status: low' || fail "$timeout claude poll did not report low quota"
  [ "$(cat "$args_log")" = "--json --provider claude" ] \
    || fail "$timeout provider poll did not request only claude"
  : > "$args_log"
  out=$(QUOTA_AXI_ARGV_LOG="$args_log" QUOTA_AXI_EXHAUSTED_DETAIL=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
    "$BIN/fm-procevent-quota.sh" poll --provider '' ${timeout_args[@]+"${timeout_args[@]}"})
  printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "$timeout aggregate poll did not report exhaustion"
  [ "$(cat "$args_log")" = '--json' ] || fail "$timeout aggregate poll filtered providers"
done
ok "timed and untimed polls scope named providers and preserve aggregate reads"

out=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "provider watch did not report exhaustion"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "provider watch did not wait through the healthy poll"
ok "provider watch blocks until a model scope is exhausted"

out=$(QUOTA_AXI_EXHAUSTED_DETAIL=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
printf '%s\n' "$detail" | jq -e '
  .best.scope == "all_models" and
  .best.runway.status == "exhausted_now"
' >/dev/null || fail "exhausted poll recorded non-triggering detail: $detail"
ok "exhausted poll records the triggering scope"

out=$(QUOTA_AXI_UNKNOWN_EXHAUSTED=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' \
  || fail "unknown headroom with exhausted runway did not wake as exhausted"
ok "poll detects exhausted runway under unknown headroom"

rm -f "$COUNT"
out=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider '' --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "aggregate watch did not report exhaustion"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "aggregate watch did not evaluate all providers"
ok "aggregate watch blocks until any scope is exhausted"

rm -f "$COUNT"
out=$(QUOTA_AXI_EMPTY_FIRST=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider '' --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "empty aggregate quota did not continue polling"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "empty aggregate quota stopped early"
ok "aggregate watch preserves empty quota uncertainty"

if err=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" arm --provider 2>&1); then
  fail "missing provider value unexpectedly armed a watch"
fi
[ "$err" = "error: --provider needs a value" ] || fail "missing provider value returned: $err"
ok "arm rejects a missing provider value"

for provider in -- codex-; do
  if err=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" arm --provider "$provider" 2>&1); then
    fail "noncanonical provider unexpectedly armed a watch: $provider"
  fi
  [ "$err" = "error: invalid provider: $provider" ] || fail "noncanonical provider returned: $err"
done
ok "arm rejects noncanonical provider identities"

out=$(FM_HOME="$LAB/retire-home" FM_STATE_OVERRIDE="$LAB/retire-state" \
  "$BIN/fm-procevent-quota.sh" retire --provider codex)
[ "$out" = "retired: quota-codex" ] || fail "provider retire targeted the wrong source: $out"
ok "provider retire resolves the armed source id"

if err=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 100.5 --provider codex --timeout 1 2>&1); then
  fail "threshold above 100 unexpectedly started polling"
fi
[ "$err" = "error: --threshold needs a percent 0-100" ] || fail "invalid threshold returned: $err"
ok "poll rejects a decimal threshold above 100"

rm -f "$COUNT"
out=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 010 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "leading-zero threshold did not evaluate quota"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "leading-zero threshold stopped before exhaustion"
ok "poll accepts a leading-zero threshold"

rm -f "$COUNT"
out=$(QUOTA_AXI_AT_THRESHOLD=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: low' || fail "quota below the threshold did not report low"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "quota at the threshold fired before dropping below it"
ok "poll fires only after quota drops below the threshold"

if err=$(QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --provider 2>&1); then
  fail "missing poll provider value unexpectedly succeeded"
fi
[ "$err" = "error: --provider needs a value" ] || fail "missing poll provider returned: $err"
ok "poll rejects a missing option value"

rm -f "$COUNT"
out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "bash timeout fallback did not poll quota"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "bash timeout fallback stopped before exhaustion"
ok "quota polling uses the shared bash timeout fallback"

for malformed in schema duplicate types range runway availability known-empty semantics-mismatch identity; do
  out=$(QUOTA_AXI_MALFORMED="$malformed" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
  printf '%s\n' "$out" | grep -qx 'status: error' || fail "$malformed snapshot did not report an error"
  printf '%s\n' "$out" | grep -qx 'condition_polls: 1' || fail "$malformed snapshot did not stop immediately"
done
ok "poll rejects malformed schema-five snapshots"

for malformed in schema6-keyless schema6-duplicate; do
  out=$(QUOTA_AXI_MALFORMED="$malformed" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
  printf '%s\n' "$out" | grep -qx 'status: error' || fail "$malformed snapshot did not report an error"
  printf '%s\n' "$out" | grep -qx 'condition_polls: 1' || fail "$malformed snapshot did not stop immediately"
done
ok "poll rejects schema-six snapshots missing or repeating an account key"

out=$(QUOTA_AXI_SCHEMA6=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider '' --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "schema 6 aggregate watch did not report the exhausted account"
printf '%s\n' "$out" | grep -qx 'condition_polls: 1' || fail "schema 6 aggregate watch did not fire on the first poll"
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
printf '%s\n' "$detail" | jq -e '
  [.summary[] | select(.provider == "codex") | .accountKey] == ["openai-codex", "openai-codex-work"] and
  ([.summary[] | select(.accountKey == "openai-codex-work") | .best.runway.status] == ["exhausted_now"]) and
  ([.summary[] | select(.accountKey == "openai-codex") | .best.effectivePercentRemaining] == [3])
' >/dev/null || fail "schema 6 aggregate detail did not keep each account separate: $detail"
ok "aggregate watch reads every schema 6 account row without combining them"

out=$(QUOTA_AXI_SCHEMA6=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider cursor --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: low' || fail "schema 6 provider watch included another provider's exhausted account"
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
printf '%s\n' "$detail" | jq -e '.provider == "cursor" and .accountKey == "default" and .best.effectivePercentRemaining == 5' >/dev/null \
  || fail "schema 6 provider detail did not name the default account: $detail"
out=$(QUOTA_AXI_SCHEMA6=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "expanded provider watch did not report the exhausted account"
printf '%s\n' "$out" | grep -qx 'condition_polls: 1' || fail "expanded provider watch did not stop immediately"
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
printf '%s\n' "$detail" | jq -e '
  .provider == "codex" and
  (.summary | length) == 2 and
  all(.summary[]; .provider == "codex") and
  ([.summary[] | select(.accountKey == "openai-codex") | .best.effectivePercentRemaining] == [3]) and
  ([.summary[] | select(.accountKey == "openai-codex-work") | .best.runway.status] == ["exhausted_now"])
' >/dev/null || fail "provider watch did not preserve independent account evidence: $detail"
ok "provider watch classifies every matching account and preserves accountKey in details"

out=$(QUOTA_AXI_SCHEMA5_PAIR=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 1 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: low' || fail "schema 5 provider watch did not bind the keyless codex row"
detail=$(printf '%s\n' "$out" | sed -n 's/^detail: //p')
printf '%s\n' "$detail" | jq -e '.provider == "codex" and (has("accountKey") | not) and .best.effectivePercentRemaining == 3' >/dev/null \
  || fail "schema 5 provider detail changed shape: $detail"
ok "the same path still binds a schema 5 row by provider alone"

rm -f "$COUNT"
out=$(QUOTA_AXI_UNKNOWN_FIRST=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "unknown quota did not continue to exhaustion"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "unknown quota stopped polling"
ok "poll preserves provider-level unknown quota"

rm -f "$COUNT"
out=$(QUOTA_AXI_KNOWN_UNKNOWN_FIRST=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "known semantics with unknown headroom did not continue polling"
printf '%s\n' "$out" | grep -qx 'condition_polls: 2' || fail "known semantics with unknown headroom stopped early"
ok "poll preserves unknown headroom under known semantics"

# One slow (timed-out) read then a good read must keep the watch live.
rm -f "$COUNT"
out=$(QUOTA_AXI_SLOW_FIRST=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' \
  || fail "one slow read then a good read did not stay live: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 3' \
  || fail "one slow read then a good read used unexpected poll count: $out"
ok "one slow read then a good read stays live"

# N consecutive timed-out reads go terminal with distinct slow-read detail.
rm -f "$COUNT"
out=$(QUOTA_AXI_ALWAYS_SLOW=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "consecutive slow reads did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 3' \
  || fail "consecutive slow reads used unexpected poll count: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read timed out' \
  || fail "consecutive slow reads omitted slow-read detail: $out"
printf '%s\n' "$out" | grep -Fq 'missing/incompatible' \
  && fail "consecutive slow reads still used the missing/incompatible detail: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive slow reads' \
  && fail "consecutive slow reads still claimed the whole streak was slow: $out"
ok "N consecutive slow reads go terminal with slow-read detail"

# A missing quota-axi still reports missing (distinct from a slow read).
rm -f "$COUNT"
out=$(PATH="$NO_QUOTA_BIN" QUOTA_AXI_COUNT="$COUNT" "$BASH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "missing quota-axi did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'detail: quota-axi is missing' \
  || fail "missing quota-axi did not report missing: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 1' \
  || fail "missing quota-axi was not reported immediately: $out"
printf '%s\n' "$out" | grep -Fq 'timed out' \
  && fail "missing quota-axi was mislabeled as a slow read: $out"
ok "missing quota-axi reports missing immediately"

# An incompatible quota-axi reports incompatible (distinct from missing and slow).
rm -f "$COUNT"
out=$(QUOTA_AXI_VERSION=0.1.50 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "incompatible quota-axi did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'detail: quota-axi is incompatible' \
  || fail "incompatible quota-axi did not report incompatible: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 1' \
  || fail "incompatible quota-axi was not reported immediately: $out"
printf '%s\n' "$out" | grep -Fq 'missing' \
  && fail "incompatible quota-axi was mislabeled as missing: $out"
printf '%s\n' "$out" | grep -Fq 'timed out' \
  && fail "incompatible quota-axi was mislabeled as a slow read: $out"
ok "incompatible quota-axi reports incompatible immediately"

# A healthy read must reset the consecutive-failure streak: two timeouts, one
# healthy, two more timeouts, then exhausted reaches the sixth poll.
rm -f "$COUNT"
out=$(QUOTA_AXI_RESET_STREAK=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' \
  || fail "reset-streak sequence did not stay live through six polls: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 6' \
  || fail "reset-streak sequence used unexpected poll count: $out"
ok "a healthy read resets the consecutive-failure streak"

# A slow --version probe is a timeout, not an incompatible tool.
rm -f "$COUNT"
out=$(QUOTA_AXI_SLOW_VERSION=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "slow version probe did not go terminal: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read timed out' \
  || fail "slow version probe omitted timeout detail: $out"
printf '%s\n' "$out" | grep -Fq 'incompatible' \
  && fail "slow version probe was mislabeled as incompatible: $out"
ok "slow version probe reports timeout not incompatible"

# A failing --version probe is an execution failure, not an incompatible tool.
rm -f "$COUNT"
out=$(QUOTA_AXI_VERSION_FAIL=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "failing version probe did not go terminal: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read failed' \
  || fail "failing version probe omitted failure detail: $out"
printf '%s\n' "$out" | grep -Fq 'incompatible' \
  && fail "failing version probe was mislabeled as incompatible: $out"
printf '%s\n' "$out" | grep -Fq 'timed out' \
  && fail "failing version probe was mislabeled as a timeout: $out"
ok "failing version probe reports failure not incompatible"

rm -f "$COUNT"
out=$(QUOTA_AXI_VERSION_FAIL=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "untimed failing version probe did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 3' \
  || fail "untimed failing version probe used unexpected poll count: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read failed' \
  || fail "untimed failing version probe omitted failure detail: $out"
printf '%s\n' "$out" | grep -Fq 'incompatible' \
  && fail "untimed failing version probe was mislabeled as incompatible: $out"
ok "untimed failing version probe reports failure not incompatible"

# Mixed streak: two immediate JSON failures then one timeout - wording names the
# streak and the last cause, without calling every failure a slow read.
rm -f "$COUNT"
out=$(QUOTA_AXI_FAIL_THEN_SLOW=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "mixed failure streak did not go terminal: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read timed out' \
  || fail "mixed failure streak omitted last-cause detail: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive slow reads' \
  && fail "mixed failure streak claimed three slow reads: $out"
ok "mixed failure streak names the last cause without calling all reads slow"

# First poll-time --version succeeds (plus a healthy JSON read); later version
# probes fail. Exactly one version launch per poll: a later execution failure
# must stay "failed", never "incompatible".
rm -f "$COUNT" "$VERSION_COUNT"
out=$(QUOTA_AXI_VERSION_OK_COUNT=1 QUOTA_AXI_VERSION_LATER=fail \
  QUOTA_AXI_COUNT="$COUNT" QUOTA_AXI_VERSION_COUNT="$VERSION_COUNT" \
  PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "later version failure did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 4' \
  || fail "later version failure used unexpected poll count: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read failed' \
  || fail "later version failure omitted failure detail: $out"
printf '%s\n' "$out" | grep -Fq 'incompatible' \
  && fail "later version failure was mislabeled as incompatible: $out"
# One successful poll-time version + three failing ones; no second probe per poll.
[ "$(cat "$VERSION_COUNT")" = 4 ] \
  || fail "expected exactly four version launches across the streak, got $(cat "$VERSION_COUNT" 2>/dev/null)"
ok "later version probe failure reports failed not incompatible"

# Same shape with a later slow version probe: timeout, not incompatible, and
# still exactly one version launch per poll.
rm -f "$COUNT" "$VERSION_COUNT"
out=$(QUOTA_AXI_VERSION_OK_COUNT=1 QUOTA_AXI_VERSION_LATER=slow \
  QUOTA_AXI_COUNT="$COUNT" QUOTA_AXI_VERSION_COUNT="$VERSION_COUNT" \
  PATH="$FAKEBIN:$PATH" "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: error' \
  || fail "later slow version probe did not go terminal: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 4' \
  || fail "later slow version probe used unexpected poll count: $out"
printf '%s\n' "$out" | grep -Fq '3 consecutive read failures; last quota-axi read timed out' \
  || fail "later slow version probe omitted timeout detail: $out"
printf '%s\n' "$out" | grep -Fq 'incompatible' \
  && fail "later slow version probe was mislabeled as incompatible: $out"
[ "$(cat "$VERSION_COUNT")" = 4 ] \
  || fail "expected exactly four version launches across the slow streak, got $(cat "$VERSION_COUNT" 2>/dev/null)"
ok "later slow version probe reports timeout not incompatible"

# Provider watches pass --provider <provider> to quota-axi at read time, while
# aggregate watches keep --json without --provider.
ARGV_LOG="$LAB/argv.log"
rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_FORBID_UNSCOPED=1 QUOTA_AXI_FORBID_PROVIDER=muse QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "scoped provider watch did not report exhaustion: $out"
[ "$(cat "$ARGV_LOG")" = $'--json --provider codex\n--json --provider codex' ] \
  || fail "provider watch passed unexpected quota-axi argv: $(cat "$ARGV_LOG")"
ok "provider watch passes --provider at read time and never runs unscoped or enumerates Muse"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider codex)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "untimed scoped provider watch did not report exhaustion: $out"
[ "$(cat "$ARGV_LOG")" = $'--json --provider codex\n--json --provider codex' ] \
  || fail "untimed provider watch passed unexpected quota-axi argv: $(cat "$ARGV_LOG")"
ok "untimed provider watch also passes --provider at read time"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider '' --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "aggregate watch failed after scoping fix: $out"
[ "$(cat "$ARGV_LOG")" = $'--json\n--json' ] \
  || fail "aggregate watch passed unexpected quota-axi argv: $(cat "$ARGV_LOG")"
ok "aggregate watch keeps unscoped --json behavior when --provider is omitted or empty"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_UNAVAILABLE_THEN_EXHAUSTED=1 QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider cursor --timeout 1)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "cursor provider watch did not survive all-unavailable exit-1 reads: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 4' || fail "cursor unavailable polls did not continue to poll 4: $out"
[ "$(cat "$ARGV_LOG")" = $'--json --provider cursor\n--json --provider cursor\n--json --provider cursor\n--json --provider cursor' ] \
  || fail "cursor watch passed unexpected quota-axi argv: $(cat "$ARGV_LOG")"
ok "timed provider watch treats an all-unavailable exit-1 snapshot as a healthy read"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_UNAVAILABLE_THEN_EXHAUSTED=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider cursor)
printf '%s\n' "$out" | grep -qx 'status: exhausted' || fail "untimed cursor watch did not survive all-unavailable exit-1 reads: $out"
printf '%s\n' "$out" | grep -qx 'condition_polls: 4' || fail "untimed cursor unavailable polls did not continue to poll 4: $out"
ok "untimed provider watch treats an all-unavailable exit-1 snapshot as a healthy read"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_UNAVAILABLE_THEN_EXHAUSTED=1 QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider '' --timeout 1)
[ "$out" = $'quota: quota\nstatus: error\ndetail: 3 consecutive read failures; last quota-axi read failed\ncondition_polls: 3' ] \
  || fail "timed aggregate watch did not end on all-unavailable exit-1 reads: $out"
[ "$(cat "$ARGV_LOG")" = $'--json\n--json\n--json' ] \
  || fail "aggregate unavailable watch passed unexpected quota-axi argv: $(cat "$ARGV_LOG")"
rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_UNAVAILABLE_THEN_EXHAUSTED=1 QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10)
[ "$out" = $'quota: quota\nstatus: error\ndetail: 3 consecutive read failures; last quota-axi read failed\ncondition_polls: 3' ] \
  || fail "untimed aggregate watch did not end on all-unavailable exit-1 reads: $out"
ok "aggregate watch treats an all-unavailable exit-1 read as a read failure"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider muse --timeout 1 2>&1) \
  || fail "already-registered muse watch poll did not exit 0 with a terminal result: $out"
[ "$out" = $'quota: quota-muse\nstatus: error\ndetail: muse quota is not watched: reading it can raise an unattended Keychain prompt\ncondition_polls: 0' ] \
  || fail "muse poll did not end with a terminal error result: $out"
[ ! -e "$ARGV_LOG" ] || fail "muse poll refusal still ran quota-axi: $(cat "$ARGV_LOG")"
RESULT_FILE="$LAB/muse-result"
printf '%s\n' "$out" > "$RESULT_FILE"
[ "$("$BIN/fm-procevent-quota.sh" classify "$RESULT_FILE")" = error ] || fail "muse poll result did not classify as error"
"$BIN/fm-procevent-quota.sh" terminal "$RESULT_FILE" || fail "muse poll result was not terminal"
if err=$(FM_HOME="$LAB/muse-home" FM_STATE_OVERRIDE="$LAB/muse-state" QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" arm --provider muse 2>&1); then
  fail "muse provider watch unexpectedly armed: $err"
fi
[ "$err" = "error: muse quota is not watched: reading it can raise an unattended Keychain prompt" ] \
  || fail "muse arm refusal returned: $err"
[ ! -e "$ARGV_LOG" ] || fail "muse arm refusal still ran quota-axi: $(cat "$ARGV_LOG")"
[ ! -e "$LAB/muse-state" ] || [ -z "$(find "$LAB/muse-state" -type f)" ] || fail "muse arm refusal registered a watch"
ok "muse provider watch is refused at arm and ends terminal at poll without any quota-axi read"

rm -f "$COUNT" "$ARGV_LOG"
out=$(QUOTA_AXI_ARGV_LOG="$ARGV_LOG" QUOTA_AXI_COUNT="$COUNT" PATH="$FAKEBIN:$PATH" \
  "$BIN/fm-procevent-quota.sh" poll --interval 0.01 --threshold 10 --provider google --timeout 1 2>&1) \
  || fail "unsupported provider watch poll did not exit 0 with a terminal result: $out"
[ "$out" = $'quota: quota-google\nstatus: error\ndetail: quota-axi does not support provider google\ncondition_polls: 0' ] \
  || fail "unsupported provider poll did not end immediately with a terminal error: $out"
[ ! -e "$ARGV_LOG" ] || fail "unsupported provider poll still ran quota-axi: $(cat "$ARGV_LOG")"
ok "a provider quota-axi does not support ends terminal at poll without a read"

printf '# all fm-procevent-quota tests passed\n'
