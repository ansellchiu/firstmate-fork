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
printf 'STARTUP DIGEST queue=%s\n' "$(cat "${FM_HOME:?}/state/queue-kind")"
SH
chmod +x "$fixture/bin/"*.sh

EXT="$fixture/.pi/extensions/fm-primary-turnend-guard.ts" FM_HOME="$fixture" \
  FM_ROOT_OVERRIDE="$fixture" node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const state = `${process.env.FM_HOME}/state`;
const marker = `${state}/.pi-pending-bearings-request`;
const handlers = new Map();
const followUps = [];
const pi = {
  on(event, handler) { handlers.set(event, [...(handlers.get(event) ?? []), handler]); },
  sendMessage() {},
  async sendUserMessage(content, options) { followUps.push({ content, options }); },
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
await start("actionable", "actionable", '<skill name="bearings" location="x">\n/bearings');
assert.ok(existsSync(marker), "displaced Bearings request is durably recorded");
emit("message_end", assistant("Captain, the scout completed."));
assert.ok(existsSync(marker), "an unrelated reply does not satisfy the request");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "next boundary forces exactly one resumption");
assert.match(followUps[0].content, /bearings/);
assert.equal(followUps[0].options.deliverAs, "followUp");
emit("message_end", assistant(digest));
assert.ok(!existsSync(marker), "rendered digest clears the pending request");
await emit("agent_settled", {});
assert.equal(followUps.length, 1, "exactly one resumption, no duplicate digest request");

// Empty queue: the agent renders the digest in its first turn; nothing is added.
await start("empty", "empty", "/bearings");
emit("message_end", assistant(digest));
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
