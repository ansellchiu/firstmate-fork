// Minimal Pi host (same shape tests/fm-pi-watch-extension.test.sh uses) that loads the REAL
// .pi/extensions/fm-primary-pi-watch.ts and invokes its fm_watch_arm_pi tool. Everything below the
// host - arm script, watcher, drain, recovery marker - is the real product in a lab home.
import { writeFileSync, readFileSync, existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let tool = null; const prompts = [];
const pi = { on() {}, registerCommand() {}, registerTool(c) { if (c.name === "fm_watch_arm_pi") tool = c; },
  sendUserMessage: async (m) => { prompts.push(m); } };
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const res = await tool.execute("lab-call-1", {}, undefined, undefined, {});
console.log("tool result:", JSON.stringify(res?.content?.[0]?.text ?? res).slice(0, 300));
await sleep(1500);
// a real captain-relevant status change: the first watcher cycle closes actionably
writeFileSync(`${process.env.FM_HOME}/state/labtask.status`, "done: lab fixture task finished\n");
const log = process.env.FM_RACE_LOG;
for (const end = Date.now() + 90000; Date.now() < end;) {
  const rows = existsSync(log) ? readFileSync(log, "utf8") : "";
  if (/confirm rc=/.test(rows) && prompts.length >= 1) break;
  await sleep(100);
}
await sleep(4000); // let the forced successor's own wake route as well
console.log(`prompts delivered to main: ${prompts.length}`);
prompts.forEach((p, i) => console.log(`--- prompt ${i + 1} ---\n${p}`));
const rejected = prompts.some((p) => p.includes("handling delivery confirmation was rejected"));
console.log(`HARD FAILURE APPENDIX PRESENT: ${rejected ? "YES" : "no"}`);
writeFileSync(`${process.env.FM_HOME}/state/.host-done`, rejected ? "rejected\n" : "clean\n");
process.exit(0);
