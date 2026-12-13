// Pi main-session pre-compaction checkpoint. Pi compacts without warning, so
// this asks the session for a narrow checkpoint before the compaction trigger,
// and defers one threshold compaction when that checkpoint has not happened.
// It never runs /stow, never writes a file, and is inert in a worker session.
//
// Lines, computed for the active model at every turn_end:
// - T, the trigger: the context window minus the reserve Pi itself resolves,
//   which is compaction.modelOverrides["<provider>/<id>"].reserveTokens, then
//   compaction.reserveTokens, then Pi's built-in 16384. A key that matches no
//   entry, or an entry whose value is unusable, falls back the same way, so a
//   typo moves the line instead of disabling it.
// - S, the stow line: T - 40000.
// The advisory fires once when usage reaches S, and arms again only after a
// later reading falls below two-thirds of S: the hysteresis bin/fm-stow-guard.sh
// owns and documents.
//
// At compaction time, a threshold compaction is cancelled once per crossing,
// and only when no checkpoint was recorded and at least 80000 tokens of window
// remain. The cancel steers the checkpoint instead, which also covers a single
// step that jumps past both lines. Manual and overflow compactions are never
// cancelled. A checkpoint is recorded when an assistant message in an active
// crossing has a line that is exactly the marker below. Once the session then
// settles idle still at or above S, the extension compacts it with
// instructions to keep that block.
import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { afkPostureRecordPresent } from "./lib/fm-branch-dispatch.ts";

export const CHECKPOINT_MARKER = "FM-PRECOMPACT-CHECKPOINT";
export const MESSAGE_TYPE = "fm-precompact-checkpoint";
export const COMPACT_INSTRUCTIONS = "Preserve the checkpoint block verbatim.";
export const PI_DEFAULT_RESERVE = 16384;
export const STOW_MARGIN = 40000;
export const CANCEL_HEADROOM = 80000;

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");

function usableTokens(value: unknown): number | undefined {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : undefined;
}

function record(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : undefined;
}

// Pi's own resolution order (settings-manager getCompactionTokenSetting),
// except that an unusable value falls back here where Pi would throw.
export function reserveTokens(settings: unknown, provider: string, id: string): number {
  const compaction = record(record(settings)?.compaction);
  const entry = record(record(compaction?.modelOverrides)?.[`${provider}/${id}`]);
  return usableTokens(entry?.reserveTokens) ??
    usableTokens(compaction?.reserveTokens) ??
    PI_DEFAULT_RESERVE;
}

export function stowLines(contextWindow: number, reserve: number): { trigger: number; stow: number; rearmBelow: number } {
  const trigger = contextWindow - reserve;
  const stow = trigger - STOW_MARGIN;
  return { trigger, stow, rearmBelow: Math.floor((stow * 2) / 3) };
}

type Options = {
  root: string;
  state: string;
  settings: () => unknown;
};

function captainAsk(options: Options): string {
  if (afkPostureRecordPresent(options.state)) {
    return "Away mode is on: do only the checkpoint, and do not ask about /stow.";
  }
  if (existsSync(join(options.root, ".fm-secondmate-home"))) {
    return "This is a secondmate home: do only the checkpoint, and do not ask about /stow.";
  }
  return "Then you may ask the captain whether to run the full /stow now; do not run it without their word.";
}

export function checkpointInstructions(options: Options, tokens: number, contextWindow: number, trigger: number): string {
  return [
    `Context is at ${tokens} of ${contextWindow} tokens; automatic compaction is expected at about ${trigger}, within about two turns.`,
    "Run the pre-compaction checkpoint now, then continue the work you were in:",
    `1. Post one checkpoint message whose first line is exactly ${CHECKPOINT_MARKER}. For each piece of work this session is holding, restate: the brief path, the inbox path, the delivery mode, the current step, the no-mistakes run id and gate, whether respond was sent, the PR URL, the pending acknowledgement command, and open decisions. Write n/a for any field that does not apply.`,
    "2. Persist the open records for that work through bin/fm-tasks-axi.sh, inspecting each note before updating it. Skip this step in a lock-refused read-only session.",
    "3. Run bin/fm-startup-memory-budget.sh report (read-only) and note its result in the checkpoint.",
    "Write no memory file, and do no archive move, eviction, offload proposal, captain hold, or secondmate cascade: those belong to a captain-invoked /stow only.",
    captainAsk(options),
  ].join("\n");
}

function assistantText(message: unknown): string {
  const content = record(message)?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => {
      const block = record(part);
      return block?.type === "text" && typeof block.text === "string" ? block.text : "";
    })
    .join("\n");
}

export function hasCheckpointMarker(message: unknown): boolean {
  if (record(message)?.role !== "assistant") return false;
  return assistantText(message).split(/\r?\n/).some((line) => line.trim() === CHECKPOINT_MARKER);
}

export function registerPrecompactCheckpoint(pi: ExtensionAPI, options: Options): void {
  // One crossing: armed until the advisory fires; then active until a reading
  // below two-thirds of S re-arms it and clears every per-crossing flag.
  let armed = true;
  let active = false;
  let cancelled = false;
  let checkpointRecorded = false;
  let compactRequested = false;

  const rearm = (): void => {
    armed = true;
    active = false;
    cancelled = false;
    checkpointRecorded = false;
    compactRequested = false;
  };

  const lines = (ctx: ExtensionContext, contextWindow: number) => {
    let settings: unknown;
    try {
      settings = options.settings();
    } catch {
      settings = undefined;
    }
    const reserve = ctx.model ? reserveTokens(settings, ctx.model.provider, ctx.model.id) : PI_DEFAULT_RESERVE;
    return stowLines(contextWindow, reserve);
  };

  pi.on("session_start", () => {
    rearm();
  });

  pi.on("turn_end", (event, ctx) => {
    if (active && hasCheckpointMarker(event.message)) checkpointRecorded = true;
    const usage = ctx.getContextUsage();
    const tokens = usage?.tokens;
    if (!usage || typeof tokens !== "number" || tokens <= 0) return;
    const { trigger, stow, rearmBelow } = lines(ctx, usage.contextWindow);
    if (tokens < rearmBelow) {
      rearm();
      return;
    }
    if (!armed || tokens < stow) return;
    armed = false;
    active = true;
    return {
      entries: [
        ...event.entries,
        {
          type: "custom_message",
          customType: MESSAGE_TYPE,
          content: checkpointInstructions(options, tokens, usage.contextWindow, trigger),
          display: true,
        },
      ],
    };
  });

  pi.on("session_before_compact", (event, ctx) => {
    if (event.reason !== "threshold" || checkpointRecorded || cancelled) return;
    const tokensBefore = event.preparation.tokensBefore;
    const contextWindow = ctx.getContextUsage()?.contextWindow ?? ctx.model?.contextWindow;
    if (typeof contextWindow !== "number" || contextWindow - tokensBefore < CANCEL_HEADROOM) return;
    const advised = active;
    armed = false;
    active = true;
    cancelled = true;
    const { trigger } = lines(ctx, contextWindow);
    const content = advised
      ? "Automatic compaction was deferred one turn. Run the pre-compaction checkpoint in the earlier message now."
      : `Automatic compaction was deferred one turn.\n${checkpointInstructions(options, tokensBefore, contextWindow, trigger)}`;
    try {
      pi.sendMessage({ customType: MESSAGE_TYPE, content, display: true }, { deliverAs: "steer" });
    } catch {
      // Without a steer there is no checkpoint to wait for, so let it compact.
      return;
    }
    return { cancel: true };
  });

  pi.on("agent_settled", (event, ctx) => {
    if (event.aborted || !checkpointRecorded || compactRequested) return;
    if (!ctx.isIdle() || ctx.hasPendingMessages()) return;
    // Pi may already have compacted this crossing at the end of the run; its
    // usage then reads unknown or small, and a second compaction would fail.
    const usage = ctx.getContextUsage();
    if (!usage || typeof usage.tokens !== "number" || usage.tokens < lines(ctx, usage.contextWindow).stow) return;
    compactRequested = true;
    ctx.compact({ customInstructions: COMPACT_INSTRUCTIONS });
  });
}

export default function (pi: ExtensionAPI): void {
  // The per-task worker template is a separate surface; a worker that
  // auto-discovers this file from a firstmate worktree stays untouched.
  if (process.env.FM_TASK_ID) return;
  const home = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
  registerPrecompactCheckpoint(pi, {
    root,
    state: process.env.FM_STATE_OVERRIDE || join(home, "state"),
    settings: () => pi.getSettings(),
  });
}
