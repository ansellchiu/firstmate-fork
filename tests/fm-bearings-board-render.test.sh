#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - row badges, the stat strip, the empty state - never on the
# template's source text.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits, and records that
  # session in this home's own store. The listener resolves its server from that
  # store; the machine-wide default has no session for this board.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    # The build's listening sample can land before this process resolves a
    # session. Recording entry makes that gap observable: a claim that dies
    # without reaching poll is not a listener.
    printf 'entered\n' > "$FM_HOME/stub-poll"
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# The build treats a claimed runner as listening before that runner resolves a
# Lavish session. Wait until the stub poll is entered or the source is no longer
# live, and require both: a claim that dies in the gap is the flake.
require_listener_reached_poll() {  # <home>
  local home=$1 i=0 owner=''
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    owner=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      LAVISH_AXI_STATE_DIR="$home/lavish-state" \
      "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
      | awk 'NR > 1 { print $3; exit }')
    if [ -s "$home/stub-poll" ] && [ "$owner" = live ]; then
      return 0
    fi
    case "$owner" in
      none|orphaned)
        if [ -s "$home/stub-poll" ]; then
          fail "the board listener reached the Lavish poll and then exited (owner: $owner)"
        fi
        fail "the board listener exited before it reached the Lavish poll (owner: $owner)"
        ;;
    esac
    sleep 0.05
  done
  fail "the board listener did not reach the Lavish poll (owner: ${owner:-none})"
}

# Build the board from <underway-json> plus <charted-json> and return what the
# renderer produced.
render_board() {  # <home> <underway-json> <charted-json> [charted_more] [charted_warning_more] [calls-json]
  local home=$1 underway=$2 charted=$3 more=${4:-0} warning_more=${5:-0} data="$1/payload.json"
  jq -n --argjson underway "$underway" --argjson charted "$charted" \
    --argjson more "$more" --argjson warning_more "$warning_more" --argjson calls "${6:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:$calls, underway:$underway, landed:[],
    charted:$charted, charted_more:$more, charted_warning_more:$warning_more}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build the board from <charted-json> alone and return what the renderer produced.
render() {  # <home> <charted-json> [charted_more] [charted_warning_more]
  render_board "$1" '[]' "$2" "${3:-0}" "${4:-0}"
}

charted_next_count() {  # <render-json>
  printf '%s' "$1" | jq -r '.stats[] | select(.label == "charted next") | .n'
}

test_a_warning_row_reads_as_a_repair_not_as_queued_work() {
  local home out
  home=$(make_home warning-badge)
  out=$(render "$home" '[
    {"id":"real-queued","repo":"sample","title":"Queued work","reason":"queued behind the cutover","dispatchable":true},
    {"id":"main-inventory","repo":"sample","title":"Main inventory integrity","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    (.charted | length) == 2
      and (.charted[0] | .title == "Queued work"
        and [.badges[] | .text] == ["waiting"] and .pickable == true)
      and (.charted[1] | .title == "Main inventory integrity"
        and [.badges[] | .text] == ["needs repair"]
        and [.badges[] | .tone] == ["danger"]
        and .pickable == false)
  ' >/dev/null || fail "a warning row did not read differently from queued work: $out"
  pass "a warning row badges needs repair while queued work keeps waiting"
}

test_warnings_are_excluded_from_the_charted_next_count() {
  local home out
  home=$(make_home warning-count)
  out=$(render "$home" '[
    {"id":"queued-one","repo":"sample","title":"One","reason":"gated","dispatchable":true},
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"},
    {"id":"warn-two","repo":"sample","title":"Inventory mismatch","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 1 ] \
    || fail "the charted next tally counted alarms as queued work: $out"
  printf '%s' "$out" | jq -e '(.charted | length) == 3' >/dev/null \
    || fail "excluding warnings from the count also dropped their rows: $out"
  pass "the charted next count counts queued work only, and still renders warnings"
}

test_a_board_of_only_warnings_still_reports_nothing_queued() {
  local home out
  home=$(make_home warning-only)
  out=$(render "$home" '[
    {"id":"warn-only","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "a warning-only board claimed queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.charted | length) == 1
  ' >/dev/null || fail "a warning-only board hid the warning or the empty state: $out"
  pass "a warning-only board reports nothing queued and still shows the warning"
}

test_omitted_warnings_never_count_as_more_queued() {
  local home out
  home=$(make_home warning-more)
  out=$(render "$home" '[
    {"id":"warn-visible","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]' 0 1)
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "an omitted warning was counted as queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.more == ["+1 more repair warning - ask firstmate for the full chart"])
      and ([.more[] | select(test("more queued"))] | length) == 0
  ' >/dev/null || fail "an omitted warning was labeled as more queued: $out"
  pass "omitted warnings remain separate from omitted queued work"
}

test_an_omitted_kind_keeps_the_existing_queued_rendering() {
  local home out
  home=$(make_home default-kind)
  out=$(render "$home" '[
    {"id":"with-reason","repo":"sample","title":"With reason","reason":"blocked on prep","dispatchable":true},
    {"id":"no-reason","repo":"sample","title":"No reason","reason":"","dispatchable":true}
  ]' 2)
  [ "$(charted_next_count "$out")" = 4 ] \
    || fail "an omitted kind changed the charted next tally: $out"
  printf '%s' "$out" | jq -e '
    ([.charted[0].badges[] | .text] == ["waiting"])
      and (.charted[1].badges == [])
  ' >/dev/null || fail "an omitted kind changed the existing queued badges: $out"
  pass "an omitted kind renders exactly as queued work always did"
}

test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status() {
  local home out
  home=$(make_home underway-name)
  out=$(render_board "$home" '[
    {"id":"fm-board-name-r1","repo":"firstmate","name":"Show task names on the board",
     "state":"working","kind":"ship","doing":"no-mistakes: review round 2"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "Show task names on the board"
          and (.sub | test("no-mistakes: review round 2"))
          and (.sub | test("ship")) and (.sub | test("firstmate"))
          and [.badges[] | .text] == ["working"])
  ' >/dev/null || fail "an underway row did not lead with the task name: $out"
  pass "an underway row leads with the task name and still reports its run status"
}

test_an_underway_identifier_label_is_not_replaced_by_run_status() {
  local home out
  home=$(make_home underway-identifier)
  out=$(render_board "$home" '[
    {"id":"mate/child-1","repo":null,"name":"mate/child-1",
     "state":"working","kind":"secondmate","doing":"fixing the failing check"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "mate/child-1"
          and (.sub | startswith("fixing the failing check · "))
          and (.title != "fixing the failing check"))
  ' >/dev/null || fail "an identifier-labelled underway row rendered as status-only: $out"
  pass "an underway identifier label is not replaced by run status"
}

test_charted_next_reads_newest_filed_first() {
  local home out
  home=$(make_home charted-order)
  out=$(render_board "$home" '[]' '[
    {"id":"oldest","repo":"sample","title":"Filed in June","reason":"queued","dispatchable":true,"filed":"2026-06-01"},
    {"id":"newest","repo":"sample","title":"Filed in August","reason":"queued","dispatchable":true,"filed":"2026-08-14T09:30:00Z"},
    {"id":"middle","repo":"sample","title":"Filed in July","reason":"queued","dispatchable":true,"filed":"2026-07-22"}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Filed in August", "Filed in July", "Filed in June"]
  ' >/dev/null || fail "charted next was not ordered newest filed first: $out"
  pass "charted next renders the most recently filed work first"
}

test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order() {
  local home out
  home=$(make_home charted-undated)
  out=$(render_board "$home" '[]' '[
    {"id":"undated-first","repo":"sample","title":"Undated one","reason":"queued","dispatchable":true},
    {"id":"dated","repo":"sample","title":"Dated","reason":"queued","dispatchable":true,"filed":"2026-07-22"},
    {"id":"undated-second","repo":"sample","title":"Undated two","reason":"queued","dispatchable":true,"filed":null}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Dated", "Undated one", "Undated two"]
  ' >/dev/null || fail "undated charted rows did not keep a stable trailing order: $out"
  pass "charted rows with no filed date follow the dated rows in payload order"
}

test_full_snapshot_question_reaches_the_rendered_decision() {
  local home a b reason snapshot calls out
  home=$(make_home full-decision-question)
  a='A: retain the existing workflow through the complete staged verification and preserve all current integrations until each dependency has reported its result.'
  b='B: defer the independent migration until the remaining review has finished, keeping the full fallback route and the final café / 東京 approval.'
  reason="Which route should proceed? $a $b"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] scope-call - Choose rollout scope (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)

## Done
EOF
  snapshot=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "the decision snapshot failed"
  # Composition consumes the complete recorded question directly. Options are
  # authored explicitly here, never inferred by parsing the stored prose.
  calls=$(printf '%s' "$snapshot" | jq '[.decisions_open[] | {
    key:.key,type:"decision",repo:"sample",title:"Rollout scope",decide:.question,
    options:[{value:"a",label:"Retain the workflow"},{value:"b",label:"Defer the migration"}]}]')
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls")
  printf '%s' "$out" | jq -e --arg question "Choose rollout scope: $reason" --arg a "$a" --arg b "$b" '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains($question) and contains($a) and contains($b))
  ' >/dev/null || fail "the rendered call lost its full question or final option: $out"
  pass "the complete snapshot question and options reach rendered decision text"
}

test_full_snapshot_question_reaches_the_rendered_decision
LONG_TITLE="Make the 'Already packed with serial' pack-screen warning readable on the smallest handheld scanner we support"
LONG_REASON="Queued, nothing blocking, waiting on the scanner vendor to confirm which firmware ships next quarter"
long_charted() {
  jq -cn --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '[
    {id:"long-gate",repo:"packsmith-app",title:$title,reason:$reason,dispatchable:true},
    {id:"long-warning",repo:"packsmith-app",title:("Repair: " + $title),reason:$reason,dispatchable:false,kind:"warning"}
  ]'
}

test_a_long_charted_row_renders_its_full_title_and_reason() {
  local home out
  home=$(make_home charted-long)
  out=$(render "$home" "$(long_charted)")
  printf '%s' "$out" | jq -e --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '
    (.charted | length) == 2
      and (.charted[0] | .title == $title and .sub == ($reason + " · packsmith-app")
        and [.badges[] | .text] == ["waiting"])
      and (.charted[1] | .title == ("Repair: " + $title)
        and .sub == ($reason + " · packsmith-app"))
  ' >/dev/null || fail "a long charted row did not render its full title and reason: $out"
  pass "a long charted row renders its full title and reason text"
}

find_chrome() {
  local c
  for c in "${FM_TEST_CHROME:-}" google-chrome google-chrome-stable chromium chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    [ -n "$c" ] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

# Lay the built board out in a real browser at phone and desktop widths and
# measure every Charted Next title and reason line: none may clip its text, and
# the long ones must wrap rather than stay on one line.
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser() {
  local home chrome probe width dom measured
  if ! chrome=$(find_chrome); then
    echo "skip: no Chrome or Chromium found for the Charted Next layout check (set FM_TEST_CHROME)"
    return 0
  fi
  home=$(make_home charted-layout)
  render "$home" "$(long_charted)" >/dev/null
  probe="$home/probe.html"
  awk '{ sub(/<\/body>/, "<script>window.addEventListener(\"load\", function () { var rows = []; document.querySelectorAll(\"#bb-charted .bb-row\").forEach(function (r) { var line = function (c) { var n = r.querySelector(c); return {clipped: n.scrollWidth > n.clientWidth, height: n.getBoundingClientRect().height, lineHeight: parseFloat(getComputedStyle(n).lineHeight)}; }; rows.push({title: line(\".bb-row__title\"), sub: line(\".bb-row__sub\"), right: r.getBoundingClientRect().right}); }); var p = document.createElement(\"pre\"); p.id = \"layout-probe\"; p.textContent = JSON.stringify({rows: rows, viewport: document.documentElement.clientWidth, pageWidth: document.documentElement.scrollWidth}); document.body.appendChild(p); });</script></body>"); print }' \
    "$home/.lavish/bearings-board.html" > "$probe"
  for width in 500 1280; do
    dom=$("$chrome" --headless=new --no-sandbox --disable-gpu --hide-scrollbars \
      --virtual-time-budget=5000 --window-size="$width,1200" --dump-dom "file://$probe" 2>/dev/null) \
      || fail "Chrome could not lay out the board at width $width"
    measured=$(printf '%s' "$dom" | node -e '
      let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
        const m = s.match(/<pre id="layout-probe">([\s\S]*?)<\/pre>/);
        const unescape = (t) => t.replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        process.stdout.write(m ? unescape(m[1]) : "");
      });')
    [ -n "$measured" ] || fail "the layout probe did not report at width $width"
    printf '%s' "$measured" | jq -e '
      (.rows | length) == 2
        and all(.rows[]; (.title.clipped | not) and (.sub.clipped | not))
        and all(.rows[]; .title.height > (.title.lineHeight * 1.5))
        and all(.rows[]; .right <= $vw) and .pageWidth <= .viewport
    ' --argjson vw "$width" >/dev/null \
      || fail "a long charted row clipped or failed to wrap at width $width: $measured"
  done
  pass "a long charted row wraps its full text at phone and desktop widths in a browser"
}

# A decision card whose `detail` carries every part a cold reader needs, in the
# order the author wrote it - deliberately not the order the card presents it.
STRUCTURED_DETAIL=$'If nothing is chosen: the release branch stays frozen and the next deploy slips a week.\n\nOption A: ship the migration now. Fastest, but the rollback is manual.\nOption B: wait for the vendor window. Safe, costs about a week.\n\nWhy B over A: the rollback gap is the only unrecoverable failure.\n\nFound: the dry run passed on all 14 tables.\n\nWhy this matters now: the vendor window closes Friday.'

test_decision_and_credential_cards_render_detail_behind_a_collapsed_disclosure() {
  local home out
  home=$(make_home disclosure-render)
  out=$(render_board "$home" '[]' '[]' 0 0 "$(jq -cn --arg detail "$STRUCTURED_DETAIL" '[
    {key:"mig",type:"decision",repo:"sample",title:"Pick a migration window",
     about:"Schema change",decide:"Which window?",detail:$detail,
     options:[{value:"a",label:"Now"},{value:"b",label:"Wait"}],recommend_value:"b"},
    {key:"tok",type:"credential",repo:"sample",title:"Provide a token",
     detail:"Plain unstructured paragraph one.\n\nPlain paragraph two.",
     options:[{value:"ok",label:"Done"}]},
    {key:"pr",type:"merge",repo:"sample",title:"Merge the fix",risk:"low",
     detail:"Flat merge note.",pr_url:"https://example.test/pull/1",
     options:[{value:"merge",label:"Merge"}]},
    {key:"bare",type:"decision",repo:"sample",title:"No detail here",
     options:[{value:"x",label:"X"}]}
  ]')")
  printf '%s' "$out" | jq -e '.error == "" and (.disclosures | length) == 4' >/dev/null \
    || fail "the board did not render a disclosure on every card: $out"
  printf '%s' "$out" | jq -e '
    all(.disclosures[]; .type == "button" and .expanded == "false" and .panelHidden == true
      and .controls == .panelId and (.panelId | length) > 0 and (.label | test("matters")))
      and ([.disclosures[].panelId] | unique | length) == 4
  ' >/dev/null || fail "a disclosure was not a labelled, collapsed button wired to its panel: $out"
  printf '%s' "$out" | jq -e '
    (.disclosures[0].headings == [
        "Why this matters now", "What was done or found",
        "What each option means and costs",
        "Why the recommendation beats the alternatives", "If nothing is chosen"])
      and (.disclosures[0].panelText | test("Fastest, but the rollback is manual"))
      and (.disclosures[0].panelText | test("Option B"))
  ' >/dev/null || fail "structured detail did not render in the reading order: $out"
  printf '%s' "$out" | jq -e '
    (.disclosures[1].headings == [])
      and (.disclosures[1].panelText | test("Plain unstructured paragraph one"))
      and (.disclosures[1].panelText | test("Plain paragraph two"))
      and (.disclosures[2].panelText | test("Flat merge note"))
      and (.disclosures[3].panelText | test("No longer-form context"))
  ' >/dev/null || fail "unstructured, merge, or missing detail did not render legibly: $out"
  pass "every card renders its detail behind a collapsed disclosure; structure is optional"
}

test_documented_detail_labels_and_paragraph_boundaries() {
  local home calls out
  home=$(make_home detail-contract)
  calls=$(node - "$ROOT/.agents/skills/bearings/SKILL.md" "$home/cases.json" <<'JS'
const fs = require("fs");
const [skill, dest] = process.argv.slice(2);
const contract = fs.readFileSync(skill, "utf8")
  .split("Use this current renderer contract's labelled parts:\n")[1]
  ?.split("\n\n")[0];
if (!contract) throw new Error("Missing owned detail-label contract");
const labels = [...contract.matchAll(/`([^`]+:)`/g)].map((m) => m[1]);
if (!labels.length) throw new Error("Empty owned detail-label contract");
const cases = [];
for (const [i, documented] of labels.entries()) {
  const label = documented.replace("<x>", "B").replace("<y>", "A");
  for (const [j, detail] of [
    `${label} sentinel-${i}-0`,
    `${label}\nsentinel-${i}-1`,
    `${label}\n\nsentinel-${i}-2`,
    `  - ${label.toLowerCase()} sentinel-${i}-3`,
    `  * ${label} sentinel-${i}-4`,
    `  • ${label} sentinel-${i}-5`,
    `  1. ${label.slice(0, -1)}\nsentinel-${i}-6`,
  ].entries()) cases.push({detail, sentinel: `sentinel-${i}-${j}`, recognized: true});
}
for (const label of ["Done:", "Otherwise:", "Why now:", "Why it matters:",
  "Do nothing:", "No decision:", "What happened:", "Recommendation:",
  "Why this matters soon:", "Findings:", "We discussed Why this matters now:",
  "Why B beats A:", "Why B instead of A:", "Why this matters now today:"]) {
  cases.push({detail: `${label} ordinary prose`, recognized: false});
}
cases.push({detail: "Why this matters now:\n\nFound:\nEvidence: checked\n\nOption A:\n\nOption B:\nbody\n\nsecond paragraph\n\nRecommend:",
  boundary: true});
for (const detail of [
  "Option A is cheaper but riskier.",
  "Option A is cheaper.\nOption B is slower.",
  "Why B is better over A in every case",
  "Some context first.\n\nOption A:",
]) cases.push({detail, prose: detail.split(/\n+/)});
fs.writeFileSync(dest, JSON.stringify(cases));
process.stdout.write(JSON.stringify(cases.map((c, i) => ({
  key: `contract-${i}`, type: "decision", repo: "sample", title: `Contract ${i}`, detail: c.detail,
  options: [{value: "ok", label: "Proceed"}]
}))));
JS
  ) || fail "could not load the owned detail-label contract"
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls")
  # shellcheck disable=SC2016 # single-quoted on purpose: ${...} below are JS template literals
  printf '%s' "$out" | node -e '
const fs = require("fs");
const cases = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const rendered = JSON.parse(fs.readFileSync(0, "utf8"));
const assert = (ok, message) => { if (!ok) throw new Error(message); };
assert(!rendered.error && rendered.disclosures.length === cases.length, "Missing cards");
const reached = new Set();
for (const [i, c] of cases.entries()) {
  const d = rendered.disclosures[i];
  assert(d.paragraphs.every((p) => p.length && !p.startsWith("\n")), `Empty/leading paragraph ${i}`);
  assert(d.items.every((p) => !p.includes(": \n")), `Leading option newline ${i}`);
  if (c.recognized) {
    const sections = d.sections.filter((s) => s.text.includes(c.sentinel));
    assert(sections.length === 1 && d.headings.length === 1, `Unrecognized documented label ${i}`);
    reached.add(sections[0].heading);
  } else if (c.boundary) {
    assert(JSON.stringify(d.headings) === JSON.stringify([
      "What was done or found", "What each option means and costs"
    ]), "Empty labelled sections survived");
    assert(JSON.stringify(d.paragraphs) === JSON.stringify([
      "Why this matters now:", "Found:", "checked", "Option A:"
    ]), "Bodiless labels were not kept as plain paragraphs");
    assert(JSON.stringify(d.items) === JSON.stringify(["Option B: body", "second paragraph", "Recommend:"]), "Option boundary lost");
  } else if (c.prose) {
    assert(d.headings.length === 0 && JSON.stringify(d.paragraphs) === JSON.stringify(c.prose),
      `Colon-less prose was dropped or altered ${i}`);
    assert(!/No longer-form context/.test(d.panelText), `Prose fell back to the empty notice ${i}`);
  } else {
    assert(d.headings.length === 0 && d.panelText === c.detail, `Prose became a heading ${i}`);
  }
}
assert(JSON.stringify([...reached]) === JSON.stringify([
  "Why this matters now", "What was done or found", "What each option means and costs",
  "Why the recommendation beats the alternatives", "If nothing is chosen"
]), "Documented labels do not cover all five headings");
' "$home/cases.json" || fail "detail renderer violated the owned label contract or paragraph boundaries"
  pass "documented labels reach all five headings; prose and paragraph boundaries survive"
}

# Lay a decision card out in a real browser and drive it: the disclosure starts
# collapsed, a click expands and collapses it without submitting, and an answer
# still queues while it is collapsed.
test_the_disclosure_expands_on_activation_and_answering_works_collapsed() {
  local home chrome probe width dom measured long
  if ! chrome=$(find_chrome); then
    echo "skip: no Chrome or Chromium found for the disclosure interaction check (set FM_TEST_CHROME)"
    return 0
  fi
  home=$(make_home disclosure-browser)
  long=$(printf 'tail-%.0s' $(seq 1 60))
  render_board "$home" '[]' '[]' 0 0 "$(jq -cn --arg detail "$STRUCTURED_DETAIL"$'\n\n'"Unbroken: $long https://example.test/$long" '[
    {key:"mig",type:"decision",repo:"sample",title:"Pick a migration window",
     about:"Schema change",decide:"Which window?",detail:($detail + $detail + $detail),
     options:[{value:"a",label:"Now",hint:"Fastest"},{value:"b",label:"Wait",hint:"Safe"},{value:"c",label:"Skip"}],
     recommend_value:"b"}]')" >/dev/null
  probe="$home/probe.html"
  node -e '
    const fs = require("fs");
    const [src, probeJs, dest] = process.argv.slice(1);
    let html = fs.readFileSync(src, "utf8");
    const stub = "<script>window.__queued = []; window.lavish = { queuePrompt: function (p, c) { window.__queued.push({ prompt: p, ctx: c }); } };</script>\n";
    html = html.replace("<script id=\"bearings-data\"", () => stub + "<script id=\"bearings-data\"");
    html = html.replace("</body>", () => "<script>" + fs.readFileSync(probeJs, "utf8") + "</script></body>");
    fs.writeFileSync(dest, html);
  ' "$home/.lavish/bearings-board.html" "$ROOT/tests/assets/board-disclosure-probe.js" "$probe"
  # headless Chrome will not open a window narrower than 500px, so each width is
  # an iframe of exactly that width and the wrapper copies the probe's report out.
  for width in 390 1280; do
    printf '%s' "<!doctype html><body style=\"margin:0\"><iframe id=f src=\"file://$probe\" style=\"border:0;width:${width}px;height:844px\"></iframe><script>document.getElementById(\"f\").addEventListener(\"load\", function () { var p = document.createElement(\"pre\"); p.id = \"disclosure-probe\"; p.textContent = this.contentDocument.getElementById(\"disclosure-probe\").textContent; document.body.appendChild(p); });</script>" > "$home/wrap-$width.html"
    dom=$("$chrome" --headless=new --no-sandbox --disable-gpu --hide-scrollbars \
      --allow-file-access-from-files --virtual-time-budget=5000 --window-size="1400,900" \
      --dump-dom "file://$home/wrap-$width.html" 2>/dev/null) \
      || fail "Chrome could not lay out the board at width $width"
    measured=$(printf '%s' "$dom" | node -e '
      let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
        const m = s.match(/<pre id="disclosure-probe">([\s\S]*?)<\/pre>/);
        const unescape = (t) => t.replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        process.stdout.write(m ? unescape(m[1]) : "");
      });')
    [ -n "$measured" ] || fail "the disclosure probe did not report at width $width"
    printf '%s' "$measured" | jq -e '
      .button.tag == "BUTTON" and .button.type == "button" and .button.tabIndex >= 0
        and (.button.insideForm | not) and .button.controlsPanel
        and .initial.expanded == "false" and (.initial.panelShown | not)
    ' >/dev/null || fail "the disclosure was not a collapsed, tabbable button outside the form at width $width: $measured"
    printf '%s' "$measured" | jq -e '
      .opened.expanded == "true" and .opened.panelShown and .opened.queuedCalls == 0
        and .closed.expanded == "false" and (.closed.panelShown | not)
    ' >/dev/null || fail "activating the disclosure did not expand and collapse it without submitting at width $width: $measured"
    printf '%s' "$measured" | jq -e '
      (.answered.queued | length) == 1 and .answered.isQueued
        and .answered.expanded == "false" and (.answered.panelShown | not)
        and (.answered.queued[0].ctx.data.selection == "a")
    ' >/dev/null || fail "an answer did not queue while the disclosure was collapsed at width $width: $measured"
    printf '%s' "$measured" | jq -e '
      (.opened.panelOverflowsX | not) and .opened.pageWidth <= .opened.viewport
        and .opened.panelHeight <= (.opened.viewportHeight * 0.5)
        and .opened.submitRight <= .opened.viewport and .opened.submitInCard
    ' >/dev/null || fail "an open disclosure overflowed or pushed the answer control at width $width: $measured"
  done
  pass "the disclosure starts collapsed, toggles without submitting, and answering works collapsed"
}

test_a_long_charted_row_renders_its_full_title_and_reason
test_decision_and_credential_cards_render_detail_behind_a_collapsed_disclosure
test_documented_detail_labels_and_paragraph_boundaries
test_the_disclosure_expands_on_activation_and_answering_works_collapsed
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser
test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status
test_an_underway_identifier_label_is_not_replaced_by_run_status
test_charted_next_reads_newest_filed_first
test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order
test_a_warning_row_reads_as_a_repair_not_as_queued_work
test_warnings_are_excluded_from_the_charted_next_count
test_a_board_of_only_warnings_still_reports_nothing_queued
test_omitted_warnings_never_count_as_more_queued
test_an_omitted_kind_keeps_the_existing_queued_rendering
