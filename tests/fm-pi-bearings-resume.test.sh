#!/usr/bin/env bash
# A first-prompt /bearings displaced by an actionable Pi session-start digest is
# resumed at the next turn boundary; an empty-queue start and an unrelated prompt
# add no duplicate digest. Drives the extension with a stub runner, no real Pi.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT=$(fm_test_tmproot fm-pi-bearings-resume)
fixture="$TMP_ROOT/home"
mkdir -p "$fixture/.pi/extensions/lib" "$fixture/bin" "$fixture/state"
cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$fixture/.pi/extensions/"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" \
  "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$fixture/.pi/extensions/lib/"
cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/fm-turnend-guard.sh"
cat > "$fixture/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
queue=$(cat "${FM_HOME:?}/state/queue-kind")
[ "$queue" = empty ] || printf 'STARTUP DIGEST queue=%s\n' "$queue"
SH
chmod +x "$fixture/bin/"*.sh

SKILL="$ROOT/.agents/skills/bearings/SKILL.md" \
  EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" FM_HOME="$fixture" \
  FM_ROOT_OVERRIDE="$fixture" node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const state = `${process.env.FM_HOME}/state`;
const marker = `${state}/.pi-pending-bearings-request`;
const handlers = new Map();
const followUps = [];
let failSends = 0;
const pi = {
  on(event, handler) { handlers.set(event, [...(handlers.get(event) ?? []), handler]); },
  sendMessage() {},
  async sendUserMessage(content, options) {
    if (failSends > 0) {
      failSends -= 1;
      throw new Error("send failed");
    }
    followUps.push({ content, options });
  },
};
(await import(pathToFileURL(process.env.EXT).href)).default(pi);
process.argv.splice(1, process.argv.length, "pi");

// Pi runs every registered handler for an event; the first defined result wins.
const emit = async (event, ...args) => {
  let result;
  for (const handler of handlers.get(event) ?? []) result ??= await handler(...args);
  return result;
};
const ctx = (id) => ({ sessionManager: { getHeader: () => ({ timestamp: new Date().toISOString() }), getSessionId: () => id } });
const digest = "## Captain's Call\n## Recently Landed\n## Underway\n## Charted Next";
const assistant = (text) => ({ message: { role: "assistant", content: [{ type: "text", text }] } });
async function start(id, queue, prompt) {
  writeFileSync(`${state}/queue-kind`, queue);
  const current = ctx(id);
  emit("session_start", { reason: "startup" }, current);
  followUps.length = 0;
  const pre = await emit("before_agent_start", { prompt }, current);
  assert.ok(pre?.message, "startup context reaches the first provider turn");
  return current;
}

// Actionable queue: the startup work answers first, so the request is resumed.
await start("actionable", "actionable", "/bearings");
assert.ok(existsSync(marker), "displaced Bearings request is durably recorded");
emit("message_end", assistant("Captain, the scout completed."));
assert.ok(existsSync(marker), "an unrelated reply does not satisfy the request");
emit("message_end", assistant("I will render Captain's Call, Recently Landed, Underway, Charted Next next."));
assert.ok(existsSync(marker), "naming the headings inline does not satisfy the request");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "next boundary forces exactly one resumption");
assert.match(followUps[0].content, /bearings/);
assert.equal(followUps[0].options.deliverAs, "followUp");
emit("message_end", assistant("## Captain's Call\nNone\n## Recently Landed"));
assert.ok(existsSync(marker), "a partial digest does not satisfy the request");
emit("message_end", assistant("## Underway\nNone\n## Charted Next\nNone"));
assert.ok(!existsSync(marker), "a digest split across assistant messages clears the pending request");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "exactly one resumption, no duplicate digest request");

// The skill's chat-response contract fixes section names and order, not markup:
// its own numbered bold-label form, and a curly apostrophe, render the digest.
for (const [id, rendered] of [
  ["numbered-bold", "1. **Captain's Call** - Nothing needs your action right now.\n2. **Recently Landed** - No recent completions are in the current baseline.\n3. **Underway** - Nothing is underway.\n4. **Charted Next** - Nothing is queued."],
  ["underscore-curly", "- __Captain\u2019s Call__\nNone\n\n**Recently Landed**\nNone\n\n**Underway**\nNone\n\n**Charted Next**\nNone"],
]) {
  await start(id, "actionable", "/bearings");
  emit("message_end", assistant(rendered));
  assert.ok(!existsSync(marker), `${id} digest clears the pending request`);
  await emit("agent_settled", {});
  assert.equal(followUps.length, 0, `${id} digest gets no duplicate resumption`);
}

// The original invocation mode is preserved in the resumption follow-up.
await start("file-mode", "actionable", "/bearings file");
assert.ok(existsSync(marker), "file-mode request is recorded");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "file-mode request is resumed");
assert.match(followUps[0].content, /\/bearings file/, "follow-up preserves the original invocation mode");
await emit("message_end", assistant(digest));

// Pi's /skill:bearings expansion wraps the skill body and appends the captain's
// arguments after the closing tag; the mode comes from those arguments.
const skillPath = process.env.SKILL;
const skillBody = readFileSync(skillPath, "utf8").replace(/^---\n[\s\S]*?\n---\n/, "").trim();
const expansion = (args) => `<skill name="bearings" location="${skillPath}">\n` +
  `References are relative to ${skillPath.replace(/\/SKILL\.md$/, "")}.\n\n${skillBody}\n</skill>${args ? `\n\n${args}` : ""}`;
for (const [args, request] of [["lavish", "/bearings lavish"], ["", "/bearings"]]) {
  await start(`skill-${args || "plain"}`, "actionable", expansion(args));
  assert.equal(JSON.parse(readFileSync(marker, "utf8")).request, request, "skill expansion records the captain's invocation");
  await emit("agent_settled", {});
  assert.equal(followUps.length, 1, "skill-expanded request is resumed");
  assert.ok(followUps[0].content.includes(`\`${request}\``), "follow-up names the captain's invocation");
  assert.doesNotMatch(followUps[0].content, /SKILL\.md/, "follow-up never names the wrapper path");
  await emit("message_end", assistant(digest));
}

// A later /bearings in the same session carries no startup work: nothing is recorded.
const later = await start("later", "actionable", "what is the weather");
followUps.length = 0;
assert.equal(await emit("before_agent_start", { prompt: "/bearings" }, later), undefined, "startup work is delivered once");
assert.ok(!existsSync(marker), "a later /bearings without startup work records nothing");
await emit("agent_settled", {});
assert.equal(followUps.length, 0, "a later /bearings gets no resumption");

// A failed send does not consume the resume budget.
await start("send-failure", "actionable", "/bearings");
failSends = 1;
await emit("agent_settled", {});
assert.equal(followUps.length, 0, "failed send delivers nothing");
assert.ok(existsSync(marker), "failed send keeps the request pending");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "failed send does not consume the resume budget");
assert.equal(JSON.parse(readFileSync(marker, "utf8")).resumes, 1, "successful send counts one resume");
await emit("message_end", assistant(digest));

// Empty queue on a resumed session: no startup message shares the turn, so
// nothing is recorded and nothing is resumed.
writeFileSync(`${state}/queue-kind`, "empty");
const resumed = ctx("empty");
emit("session_start", { reason: "resume" }, resumed);
followUps.length = 0;
assert.equal(await emit("before_agent_start", { prompt: "/bearings" }, resumed), undefined, "empty queue adds no startup message");
assert.ok(!existsSync(marker), "empty-queue start records nothing");
await emit("agent_settled", {});
assert.equal(followUps.length, 0, "empty-queue start adds no resumption");

// Unrelated first prompt: never recorded, never resumed.
await start("unrelated", "actionable", "what is the weather");
assert.ok(!existsSync(marker), "unrelated prompt records nothing");
await emit("agent_settled", {});
assert.equal(followUps.length, 0, "unrelated prompt gets no Bearings digest");

// Resumption is bounded, and an abort drops the request.
await start("bounded", "actionable", "/bearings");
for (let i = 0; i < 5; i += 1) await emit("agent_settled", {});
assert.equal(followUps.length, 3, "resumption is bounded");
assert.ok(!existsSync(marker), "exhausted request is cleared");
await start("aborted", "actionable", "/bearings");
await emit("agent_settled", { aborted: true });
assert.equal(followUps.length, 0, "abort does not resume");
await emit("session_shutdown");
JS
pass "Pi first-prompt /bearings displaced by actionable startup is resumed exactly once"
