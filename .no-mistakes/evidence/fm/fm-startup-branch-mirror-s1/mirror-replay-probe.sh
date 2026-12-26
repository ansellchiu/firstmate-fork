#!/usr/bin/env bash
# Live probe: real installed Pi SDK (1.10.0) main AgentSession + the real
# fm-branch-supervision extension. A local never-contacted fake provider
# (fetch intercepted in-process) lets the supervision branch actually issue its
# first provider request, which is captured and measured.
#
# Usage: mirror-replay-probe.sh <worktree-root> <ext-ts-file> <label> <dialog> <cursor>
#   dialog: large (680 msgs, ~747KB, mirrors the incident) | small (6 msgs) | many-short (60 msgs) | huge-latest
#   cursor: torn | absent
set -u
ROOT=$1 EXT=$2 LABEL=$3 DIALOG=$4 CURSOR=$5
OUTDIR=${OUTDIR:?}
PI_PACKAGE_DIR=${PI_PACKAGE_DIR:?}
RELEASE_NM=$(cd "$PI_PACKAGE_DIR/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-mirror-probe.XXXXXX")
repo="$TMP/repo" home="$TMP/home" agentdir="$TMP/agent-dir"
mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state" "$home/config" "$agentdir"
cp "$EXT" "$repo/.pi/extensions/fm-branch-supervision.ts"
cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$repo/.pi/extensions/"
cp "$ROOT"/.pi/extensions/lib/*.ts "$repo/.pi/extensions/lib/"
cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/"
ln -s "$RELEASE_NM" "$repo/node_modules"
cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then printf 'confirmed %s\n' "$2" >> "$FM_LIVE_WATCH_LOG"; exit 0; fi
printf 'arm pid=%s\n' "$$" >> "$FM_LIVE_WATCH_LOG"
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=probe-gen\n' "$$"
trap 'exit 0' TERM INT
while :; do
  if [ -e "$FM_LIVE_WATCH_TRIGGER" ]; then
    reason=$(cat "$FM_LIVE_WATCH_TRIGGER"); rm -f "$FM_LIVE_WATCH_TRIGGER"
    printf '%s\n' "$reason"; exit 0
  fi
  sleep 0.02
done
SH
chmod +x "$repo/bin/fm-operational-input.sh" "$repo/bin/fm-watch-arm.sh"
case "$CURSOR" in
  torn) printf '{torn-json' > "$home/state/.branch-mirror-cursor" ;;
  absent) : ;;
esac

BRANCH_PLUGIN="$repo/.pi/extensions/fm-branch-supervision.ts" WATCH_PLUGIN="$repo/.pi/extensions/fm-primary-pi-watch.ts" \
FM_HOME="$home" FM_REAL_ROOT="$ROOT" FM_WATCH_ROOT="$repo" DIALOG="$DIALOG" LABEL="$LABEL" OUTDIR="$OUTDIR" \
FM_LIVE_WATCH_LOG="$TMP/watch.log" FM_LIVE_WATCH_TRIGGER="$TMP/watch.trigger" \
PI_CODING_AGENT_DIR="$agentdir" PI_PACKAGE_DIR="$PI_PACKAGE_DIR" NODE_NO_WARNINGS=1 \
node --input-type=module <<'EOF'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const home = process.env.FM_HOME, agentDir = process.env.PI_CODING_AGENT_DIR;
mkdirSync(`${home}/projects/live-probe`, { recursive: true });
writeFileSync(`${home}/state/live-probe.meta`, `project=${home}/projects/live-probe\nwindow=fm-live-probe\n`);
writeFileSync(`${home}/state/.wake-queue`, "1\t1\tsignal\tlive-probe.status\tsignal: mirror cap probe\n");
// Branch follows main's model; both resolve the same local fake provider.
writeFileSync(`${agentDir}/models.json`, JSON.stringify({ providers: { "fm-probe": {
  baseUrl: "https://fm-probe.invalid/v1", api: "openai-completions", apiKey: "fm-probe-placeholder",
  models: [{ id: "fm-probe-model", name: "probe", contextWindow: 2000000, maxTokens: 512 }],
} } }));
const requests = [];
globalThis.fetch = async (input, options) => {
  const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  if (!url.startsWith("https://fm-probe.invalid/")) throw new Error(`unexpected request ${url}`);
  requests.push(JSON.parse(options.body));
  const chunk = (delta, fr) => `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "fm-probe-model", choices: [{ index: 0, delta, finish_reason: fr }] })}\n\n`;
  return new Response(chunk({ role: "assistant", content: "ACK" }, null) + chunk({}, "stop") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
};
const sdk = await import(pathToFileURL(`${process.env.PI_PACKAGE_DIR}/dist/index.js`).href);
process.env.FM_ROOT_OVERRIDE = process.env.FM_REAL_ROOT;
const branchMod = await import(pathToFileURL(process.env.BRANCH_PLUGIN).href);
process.env.FM_ROOT_OVERRIDE = process.env.FM_WATCH_ROOT;
const watchMod = await import(pathToFileURL(process.env.WATCH_PLUGIN).href);
const offers = [], errors = [];
const settings = sdk.SettingsManager.create(home, agentDir);
const loader = new sdk.DefaultResourceLoader({ cwd: home, agentDir, settingsManager: settings,
  extensionFactories: [branchMod.default, watchMod.default, (pi) => { pi.events.on("fm-branch-supervision:dispatch", (o) => offers.push(o)); }],
  noSkills: true, noPromptTemplates: true, noThemes: true, noContextFiles: true });
await loader.reload();
if (loader.getExtensions().errors.length) throw new Error(JSON.stringify(loader.getExtensions().errors));
const runtime = await sdk.ModelRuntime.create({ authPath: `${agentDir}/auth.json`, modelsPath: `${agentDir}/models.json` });
const registry = new sdk.ModelRegistry(runtime); await registry.refresh();
const model = registry.find("fm-probe", "fm-probe-model");
// Prepopulate the main dialog the way a long-running captain session has it.
const sm = sdk.SessionManager.create(home, `${home}/main-sessions`);
const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const add = (role, text) => sm.appendMessage(role === "user"
  ? { role, content: [{ type: "text", text }], timestamp: Date.now() }
  : { role, content: [{ type: "text", text }], api: "openai-completions", provider: "fm-probe", model: "fm-probe-model", usage, stopReason: "stop", timestamp: Date.now() });
let dialogBytes = 0, dialogCount = 0;
const push = (role, text) => { add(role, text); dialogBytes += Buffer.byteLength(text); dialogCount += 1; };
if (process.env.DIALOG === "large") {
  // 680 messages, ~747 KB total: mirrors the incident's 679 messages / 747 KB.
  for (let i = 0; i < 680; i += 1) {
    const size = i % 2 === 0 ? 300 : 1897;
    push(i % 2 === 0 ? "user" : "assistant", `msg-${i} ` + "x".repeat(size));
  }
} else if (process.env.DIALOG === "small") {
  for (let i = 0; i < 6; i += 1) push(i % 2 === 0 ? "user" : "assistant", `small-${i} hello`);
} else if (process.env.DIALOG === "many-short") {
  for (let i = 0; i < 60; i += 1) push(i % 2 === 0 ? "user" : "assistant", `short-${i}`);
} else if (process.env.DIALOG === "huge-latest") {
  for (let i = 0; i < 10; i += 1) push(i % 2 === 0 ? "user" : "assistant", `pre-${i} ` + "p".repeat(500));
  push("user", "huge-latest " + "z".repeat(40000));
}
const created = await sdk.createAgentSession({ cwd: home, agentDir, settingsManager: settings, resourceLoader: loader,
  sessionManager: sm, modelRuntime: runtime, model, noTools: "builtin", sessionStartEvent: { type: "session_start", reason: "startup" } });
const session = created.session;
await session.bindExtensions({ onError: (e) => errors.push(String(e?.error ?? e)) });
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const armed = await session.getToolDefinition("fm_watch_arm_pi").execute("probe-arm", {}, undefined, undefined, {});
if (!armed.details?.ok) throw new Error(`watcher did not arm ${JSON.stringify(armed.details)}`);
const waitFor = async (pred, label) => { for (let i = 0; i < 600; i += 1) { if (pred()) return; await new Promise((r) => setTimeout(r, 50)); } throw new Error(`timeout ${label}; requests=${requests.length} offers=${offers.length} errors=${JSON.stringify(errors)}`); };
await waitFor(() => existsSync(process.env.FM_LIVE_WATCH_LOG) && readFileSync(process.env.FM_LIVE_WATCH_LOG, "utf8").includes("arm pid="), "arm");
writeFileSync(process.env.FM_LIVE_WATCH_TRIGGER, "signal: mirror cap probe\n");
const isBranch = (r) => JSON.stringify(r.messages).includes("fm_branch_report");
await waitFor(() => requests.some(isBranch), "branch provider request");
const br = requests.find(isBranch);
const textOf = (m) => typeof m.content === "string" ? m.content : (m.content ?? []).map((p) => p.text ?? "").join("");
const userMsgs = br.messages.filter((m) => m.role === "user").map(textOf);
const mirrored = userMsgs.filter((t) => /^\[(captain|main)\] /.test(t));
const notices = userMsgs.filter((t) => /^\(\d+ earlier mirrored entr(y is|ies are) not shown\)$/.test(t));
const reqBytes = Buffer.byteLength(JSON.stringify(br));
const mirroredBytes = mirrored.reduce((s, t) => s + Buffer.byteLength(t), 0);
const cursor = existsSync(`${home}/state/.branch-mirror-cursor`) ? readFileSync(`${home}/state/.branch-mirror-cursor`, "utf8").trim() : "(none)";
const summary = { label: process.env.LABEL, dialog: process.env.DIALOG, mainDialogMessages: dialogCount, mainDialogBytes: dialogBytes,
  branchRequestMessages: br.messages.length, branchRequestBytes: reqBytes, approxBranchFirstTurnTokens: Math.round(reqBytes / 4),
  mirroredEntries: mirrored.length, mirroredBytes, notices, firstMirrored: (mirrored[0] ?? "").slice(0, 40), lastMirrored: (mirrored.at(-1) ?? "").slice(0, 40),
  lastMirroredChars: (mirrored.at(-1) ?? "").length, mirrorCursorAfter: cursor, extensionErrors: errors };
writeFileSync(`${process.env.OUTDIR}/${process.env.LABEL}-branch-request.json`, JSON.stringify(br, null, 1));
console.log(JSON.stringify(summary, null, 2));
await session.extensionRunner.emit({ type: "session_shutdown", reason: "quit" });
await session.dispose();
process.exit(0);
EOF
status=$?
pkill -f "$repo/bin/fm-watch-arm.sh" 2>/dev/null
rm -rf "$TMP"
exit $status
