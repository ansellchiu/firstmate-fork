import { appendFileSync, readFileSync } from "node:fs";
import { type AssistantMessage, createAssistantMessageEventStream } from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

function textOf(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.filter((i: any) => i && i.type === "text" && typeof i.text === "string").map((i: any) => i.text).join("\n");
}
function assistant(model: any): AssistantMessage {
  return { role: "assistant", content: [], api: model.api, provider: model.provider, model: model.id,
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    stopReason: "stop", timestamp: Date.now() };
}
// Bearings chat-response contract form (.agents/skills/bearings/SKILL.md): four named sections.
const DIGEST = "BEARINGS_DIGEST\n1. **Captain's Call** - Nothing needs your action right now.\n2. **Recently Landed** - scout-x completed its survey.\n3. **Underway** - Nothing is underway.\n4. **Charted Next** - Nothing is queued.";
const DISPLACED = "Captain, scout-x completed and the startup wake is handled. Fleet is quiet.";
const INLINE = "I will render Captain's Call, Recently Landed, Underway, Charted Next next.";

export default function (pi: ExtensionAPI): void {
  pi.registerProvider("lab-local", {
    baseUrl: "http://127.0.0.1/unused", apiKey: "offline-test-only", api: "lab-local-api",
    models: [{ id: "deterministic", name: "Deterministic bearings lab provider", reasoning: false, input: ["text"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 65536, maxTokens: 256 }],
    streamSimple(model, context) {
      const stream = createAssistantMessageEventStream();
      const state = `${process.env.FM_HOME}/state`;
      const mode = readFileSync(`${state}/provider-mode`, "utf8").trim();
      const users = context.messages.filter((m: any) => m.role === "user").map((m: any) => textOf(m.content));
      const last = users[users.length - 1] ?? "";
      const all = users.join("\n");
      const hasStartup = all.includes("STARTUP_DIGEST");
      const followUp = last.includes("PENDING CAPTAIN REQUEST");
      let reply: string;
      if (mode === "always-inline") reply = INLINE;
      else if (followUp) reply = DIGEST;
      else if (mode === "compliant") reply = DIGEST;
      else if (/(^|\n)\/bearings|<skill name="bearings"/.test(all) && hasStartup) reply = DISPLACED;
      else reply = "Captain, shipshape.";
      const named = (last.match(/initiating `([^`]*)`/) ?? [])[1] ?? "";
      appendFileSync(`${state}/provider-calls`, JSON.stringify({ call: users.length, startupInContext: hasStartup, followUp, followUpNames: named, lastUser: last.slice(0, 600), reply: reply.split("\n")[0] }) + "\n");
      const output = assistant(model);
      queueMicrotask(() => {
        stream.push({ type: "start", partial: output });
        output.content.push({ type: "text", text: reply } as any);
        stream.push({ type: "text_start", contentIndex: 0, partial: output });
        stream.push({ type: "text_delta", contentIndex: 0, delta: reply, partial: output });
        stream.push({ type: "text_end", contentIndex: 0, content: reply, partial: output });
        stream.push({ type: "done", reason: "stop", message: output });
        stream.end();
      });
      return stream;
    },
  });
}
