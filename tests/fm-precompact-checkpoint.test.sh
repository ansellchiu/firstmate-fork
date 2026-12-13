#!/usr/bin/env bash
# Executes the Pi main-session pre-compaction checkpoint extension's events
# against a fake Pi API and a temporary home, without a model or SDK install.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-precompact)

# The heredoc lives in a function body, not inside $( ... ): stock macOS
# Bash 3.2 mis-scans template-literal backticks in a heredoc nested in a
# command substitution and fails to parse the file.
run_assertions() {
  cd "$ROOT"
  FM_PRECOMPACT_TMP="$TMP_ROOT" NODE_NO_WARNINGS=1 node --input-type=module-typescript <<'TS'
import assert from "node:assert/strict";
import { mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import checkpointExtension, {
  CHECKPOINT_MARKER, COMPACT_INSTRUCTIONS, MESSAGE_TYPE, registerPrecompactCheckpoint,
} from "./.pi/extensions/fm-primary-precompact-checkpoint.ts";

const tmp = process.env.FM_PRECOMPACT_TMP as string;
let seq = 0;

function check(name: string, body: () => void) {
  try {
    body();
  } catch (error) {
    console.error(`Assertion failed: ${name}`);
    throw error;
  }
  console.log(`pass\t${name}`);
}

function freshHome(): { root: string; state: string } {
  const root = join(tmp, `home-${++seq}`);
  mkdirSync(join(root, "state"), { recursive: true });
  return { root, state: join(root, "state") };
}

// qwen4-max on a 1M window with the reviewed 600000 reserve: T=400000, S=360000,
// re-arm below 240000.
const MODEL = { provider: "alibaba-plan", id: "qwen4-max", contextWindow: 1_000_000 };
const SETTINGS = { compaction: { modelOverrides: { "alibaba-plan/qwen4-max": { reserveTokens: 600000, keepRecentTokens: 64000 } } } };

function harness({ settings = SETTINGS as unknown, model = MODEL, home = freshHome(), viaDefault = false } = {}) {
  const handlers = new Map<string, any>();
  const steered: any[] = [];
  const compacts: any[] = [];
  let tokens: number | null = 0;
  let idle = true;
  const pi: any = {
    on(name: string, fn: any) { handlers.set(name, fn); },
    sendMessage(message: any, options: any) { steered.push({ ...message, options }); },
    getSettings() { return settings; },
  };
  const ctx: any = {
    model,
    getContextUsage: () => ({ tokens, contextWindow: model.contextWindow, percent: null }),
    isIdle: () => idle,
    hasPendingMessages: () => false,
    compact(options: any) { compacts.push(options); },
  };
  if (viaDefault) checkpointExtension(pi);
  else registerPrecompactCheckpoint(pi, { root: home.root, state: home.state, settings: () => settings });
  handlers.get("session_start")?.({ type: "session_start", reason: "startup" }, ctx);
  const turn = (at: number | null, text = "working") => {
    tokens = at;
    return handlers.get("turn_end")?.({
      type: "turn_end", entries: [], message: { role: "assistant", content: [{ type: "text", text }] },
    }, ctx);
  };
  const compact = (reason: string, tokensBefore: number) =>
    handlers.get("session_before_compact")?.({ type: "session_before_compact", reason, preparation: { tokensBefore } }, ctx);
  const settle = (aborted = false) => handlers.get("agent_settled")?.({ type: "agent_settled", aborted }, ctx);
  const advisory = (result: any) =>
    (result?.entries ?? []).filter((e: any) => e.type === "custom_message" && e.customType === MESSAGE_TYPE);
  return { handlers, steered, compacts, turn, compact, settle, advisory, setIdle: (v: boolean) => { idle = v; }, setTokens: (v: number | null) => { tokens = v; }, home };
}

check("the advisory fires once at the stow line, not before", () => {
  const h = harness();
  assert.equal(h.advisory(h.turn(359_999)).length, 0);
  const fired = h.advisory(h.turn(360_000));
  assert.equal(fired.length, 1);
  assert.equal(fired[0].display, true);
  assert.match(fired[0].content, /Context is at 360000 of 1000000 tokens/);
  assert.match(fired[0].content, /about 400000/);
  assert.match(fired[0].content, new RegExp(`first line is exactly ${CHECKPOINT_MARKER}`));
  assert.equal(h.advisory(h.turn(380_000)).length, 0);
});

check("threshold compaction is cancelled once, and a second crossing without a new arm does not cancel again", () => {
  const h = harness();
  h.turn(100_000);
  assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
  assert.equal(h.steered.length, 1);
  assert.equal(h.steered[0].options.deliverAs, "steer");
  assert.equal(h.compact("threshold", 410_000), undefined);
  // Fall back toward, but not below, two-thirds of S, then cross again.
  h.turn(250_000);
  assert.equal(h.advisory(h.turn(370_000)).length, 0);
  assert.equal(h.compact("threshold", 400_500), undefined);
  assert.equal(h.steered.length, 1);
});

check("the re-arm boundary is two-thirds of the stow line", () => {
  const h = harness();
  assert.equal(h.advisory(h.turn(360_000)).length, 1);
  assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
  h.turn(240_000);
  assert.equal(h.advisory(h.turn(360_000)).length, 0, "exactly two-thirds of S must not re-arm");
  assert.equal(h.compact("threshold", 400_001), undefined);
  h.turn(239_999);
  assert.equal(h.advisory(h.turn(360_000)).length, 1, "below two-thirds of S re-arms");
  assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
});

check("overflow and manual compactions are never cancelled", () => {
  const h = harness();
  h.turn(360_000);
  for (const reason of ["overflow", "manual"]) {
    assert.equal(h.compact(reason, 400_001), undefined);
    assert.equal(h.compact(reason, 100_000), undefined);
  }
  assert.equal(h.steered.length, 0);
  // Neither consumed the crossing's one threshold deferral.
  assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
});

check("a missed stow line still checkpoints at compaction time, then compacts at a clean boundary", () => {
  const h = harness();
  h.turn(100_000);
  // One step jumps past both lines (an observed 363,500-token jump).
  assert.deepEqual(h.compact("threshold", 463_500), { cancel: true });
  assert.equal(h.steered.length, 1);
  assert.match(h.steered[0].content, /deferred one turn/);
  assert.match(h.steered[0].content, new RegExp(`first line is exactly ${CHECKPOINT_MARKER}`));
  assert.match(h.steered[0].content, /bin\/fm-tasks-axi\.sh/);
  assert.match(h.steered[0].content, /bin\/fm-startup-memory-budget\.sh report/);
  h.turn(470_000, `${CHECKPOINT_MARKER}\nbrief: n/a`);
  h.setIdle(false);
  h.settle();
  assert.equal(h.compacts.length, 0, "no compaction while the agent is busy");
  h.setIdle(true);
  h.settle(true);
  assert.equal(h.compacts.length, 0, "no compaction after an aborted run");
  h.settle();
  assert.deepEqual(h.compacts, [{ customInstructions: COMPACT_INSTRUCTIONS }]);
  h.settle();
  assert.equal(h.compacts.length, 1, "compacts once per crossing");
  assert.equal(h.compact("threshold", 480_000), undefined);
});

check("a recorded checkpoint lets the threshold compaction proceed", () => {
  const h = harness();
  h.turn(365_000);
  h.turn(380_000, `Done.\n${CHECKPOINT_MARKER}\n- current step: 2`);
  assert.equal(h.compact("threshold", 400_001), undefined);
  assert.equal(h.steered.length, 0);
});

check("no follow-up compaction once Pi has already compacted the crossing", () => {
  for (const after of [null, 30_000]) {
    const h = harness();
    h.turn(365_000);
    h.turn(380_000, CHECKPOINT_MARKER);
    // Pi compacted at the end of the run, so usage reads unknown or small.
    h.setTokens(after);
    h.settle();
    assert.equal(h.compacts.length, 0, String(after));
  }
});

check("the marker outside an active crossing records nothing", () => {
  const h = harness();
  h.turn(100_000, CHECKPOINT_MARKER);
  h.settle();
  assert.equal(h.compacts.length, 0);
  assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
});

check("no cancel without 80K of window left", () => {
  const h = harness();
  h.turn(360_000);
  assert.equal(h.compact("threshold", 920_001), undefined);
  assert.equal(h.steered.length, 0);
  assert.deepEqual(h.compact("threshold", 920_000), { cancel: true });
});

check("a modelOverrides key typo falls back to the default reserve instead of disabling the line", () => {
  for (const settings of [
    { compaction: { modelOverrides: { "alibaba-plan/qwen4max": { reserveTokens: 600000 } } } },
    { compaction: { modelOverrides: { "alibaba-plan/qwen4-max": { reserveToken: 600000 } } } },
    { compaction: { modelOverrides: { "alibaba-plan/qwen4-max": { reserveTokens: "600000" } } } },
    { compaction: { modelOverrides: { "alibaba-plan/qwen4-max": "bad" } } },
    {},
  ]) {
    const h = harness({ settings });
    // T = 1000000 - 16384 = 983616, S = 943616.
    assert.equal(h.advisory(h.turn(943_615)).length, 0, JSON.stringify(settings));
    const fired = h.advisory(h.turn(943_616));
    assert.equal(fired.length, 1, JSON.stringify(settings));
    assert.match(fired[0].content, /about 983616/);
  }
  const ordinary = harness({ settings: { compaction: { reserveTokens: 500000 } } });
  assert.equal(ordinary.advisory(ordinary.turn(460_000)).length, 1, "the ordinary reserve applies with no entry");
  const thrown = harness({ settings: undefined });
  assert.equal(thrown.advisory(thrown.turn(943_616)).length, 1);
});

check("the /afk away-posture record removes the /stow ask; a leftover daemon flag does not, and a present captain may be asked", () => {
  const present = harness();
  assert.match(present.advisory(present.turn(360_000))[0].content, /may ask the captain whether to run the full \/stow/);
  const away = harness();
  writeFileSync(join(away.home.state, ".afk-contract"), [
    "version: 2",
    "entered: 2026-12-13T02:00:00Z",
    "confirmed: 2026-12-13T02:00:05Z",
    "words: |-",
    "  reviewing the checkpoint hook",
    "",
  ].join("\n"));
  const content = away.advisory(away.turn(360_000))[0].content;
  assert.doesNotMatch(content, /may ask the captain/);
  assert.match(content, /do not ask about \/stow/);
  const legacy = harness();
  writeFileSync(join(legacy.home.state, ".afk"), "quiet\n");
  assert.match(legacy.advisory(legacy.turn(360_000))[0].content, /may ask the captain whether to run the full \/stow/);
});

function snapshot(dir: string, out = new Map<string, string>()): Map<string, string> {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const stat = statSync(path);
    if (stat.isDirectory()) snapshot(path, out);
    else out.set(path, `${stat.mtimeMs}:${readFileSync(path, "utf8")}`);
  }
  return out;
}

check("the hook writes no memory file or any other file in its home", () => {
  const home = freshHome();
  mkdirSync(join(home.root, "data"), { recursive: true });
  mkdirSync(join(home.root, "config"), { recursive: true });
  for (const file of ["data/captain.md", "data/captain-shared.md", "data/learnings.md", "data/backlog.md", "config/startup-memory-budget"]) {
    writeFileSync(join(home.root, file), `${file}\n`);
  }
  const before = snapshot(home.root);
  const saved = { FM_HOME: process.env.FM_HOME, FM_TASK_ID: process.env.FM_TASK_ID, FM_STATE_OVERRIDE: process.env.FM_STATE_OVERRIDE };
  process.env.FM_HOME = home.root;
  delete process.env.FM_TASK_ID;
  delete process.env.FM_STATE_OVERRIDE;
  try {
    const h = harness({ viaDefault: true });
    assert.equal(h.advisory(h.turn(360_000)).length, 1);
    assert.deepEqual(h.compact("threshold", 400_001), { cancel: true });
    h.turn(405_000, CHECKPOINT_MARKER);
    h.settle();
    assert.equal(h.compacts.length, 1);
    h.turn(80_000);
    h.compact("threshold", 400_001);
  } finally {
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
  assert.deepEqual([...snapshot(home.root)], [...before]);
});

check("a worker session registers nothing", () => {
  const saved = process.env.FM_TASK_ID;
  process.env.FM_TASK_ID = "fixture-task";
  try {
    const h = harness({ viaDefault: true });
    assert.equal(h.handlers.size, 0);
  } finally {
    if (saved === undefined) delete process.env.FM_TASK_ID;
    else process.env.FM_TASK_ID = saved;
  }
});
TS
}

if ! results=$(run_assertions); then
  printf '%s\n' "$results" >&2
  fail 'pre-compaction checkpoint assertions failed'
fi
while IFS=$'\t' read -r result name; do
  case "$result" in
    pass) pass "$name" ;;
    *) fail "unexpected assertion result: $result $name" ;;
  esac
done <<< "$results"
