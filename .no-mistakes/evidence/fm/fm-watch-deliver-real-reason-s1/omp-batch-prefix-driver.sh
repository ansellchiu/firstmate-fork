#!/usr/bin/env bash
# Drives the real .omp/extensions/fm-primary-omp-watch.ts (from SRC) over a fake omp API,
# with an arm child whose close is "batch summary heartbeat line" + "stale: fm-a ..." line.
set -u
SRC=${1:?worktree}; T=$(mktemp -d "${TMPDIR:-/tmp}/omp-bp.XXXXXX"); repo=$T/repo; home=$T/home
mkdir -p "$repo/.omp/extensions" "$repo/.pi/extensions/lib" "$repo/bin" "$repo/node_modules/typebox" "$home/state"
cp "$SRC/.omp/extensions/fm-primary-turnend-guard.ts" "$SRC/.omp/extensions/fm-primary-omp-watch.ts" "$repo/.omp/extensions/"
cp "$SRC/.pi/extensions/lib/fm-operational-input.ts" "$SRC/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$repo/.pi/extensions/lib/"
cp "$SRC/bin/fm-operational-input.sh" "$SRC/bin/fm-supervision-engine-lib.sh" "$repo/bin/"
printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' > "$repo/node_modules/typebox/package.json"
printf 'export const Type = { Object(p) { return { type: "object", properties: p }; } };\n' > "$repo/node_modules/typebox/index.js"
cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
if [ ! -e "${FM_HOME:?}/state/.e2e-fired" ]; then
  : > "$FM_HOME/state/.e2e-fired"; sleep 1
  printf 'heartbeat: batched routine activity: 5 event(s) over 14s, no captain-relevant event among them\nstale: fm-a (idle 271s, possible wedge)\n'
  exit 0
fi
sleep 30
SH
chmod +x "$repo/bin/"*.sh
NODE_NO_WARNINGS=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_OMP_ARM_READY_TIMEOUT_MS=3000 FM_WATCH_REARM_RETRY_LIMIT=1 FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 \
  EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" node --input-type=module <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const handlers = new Map(); let tool = null; const sent = [];
const pi = { on(e, h) { handlers.set(e, h); }, registerCommand() {}, registerTool(t) { tool = t; },
  sendUserMessage(m, o) { sent.push({ m, o }); return undefined; } };
const mod = await import(pathToFileURL(process.env.EXT).href);
mod.default(pi);
await tool.execute();
for (const end = Date.now() + 8000; sent.length === 0 && Date.now() < end;) await new Promise((r) => setTimeout(r, 50));
console.log(`delivered follow-ups: ${sent.length}`);
for (const s of sent) console.log(`DELIVERED: ${JSON.stringify(s.m)}`);
const ok = sent.length === 1 && /WATCHER WAKE: stale: fm-a \(idle 271s, possible wedge\)/.test(sent[0].m) && !/WATCHER WAKE: heartbeat: batched/.test(sent[0].m);
console.log(ok ? "RESULT: PASS - wake reason is the stale trigger" : "RESULT: FAIL - wake reason is not the stale trigger");
await handlers.get("session_shutdown")?.({}, {});
process.exit(ok ? 0 : 1);
EOF
rc=$?; pkill -f "$T/repo/bin/fm-watch-arm.sh" 2>/dev/null; rm -rf "$T"; exit $rc
