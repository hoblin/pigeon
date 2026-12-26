import type { ExtensionContext } from "@earendil-works/pi-coding-agent";

import { lines, text } from "./naming.ts";

type Json = { [key: string]: any };

const MESSAGE_SHARE = 0.5;
const SNAPSHOT_SHARE = 0.3;
const MAX_TOKENS = 1_500;
// Pi's own compaction estimate, which Pi does not export.
const CHARACTERS_PER_TOKEN = 4;
const IMAGE_CHARACTERS = 4_800;
const PROMPT = `You are compressing the oldest part of a long conversation between a person and an
assistant into a snapshot. The snapshot replaces those messages in the assistant's
memory: the later messages stay as they were, and the assistant reads your snapshot
ahead of them as the record of what happened before.

Write what a good colleague would need to pick the conversation up: what the person
asked, what the assistant found and answered, decisions and conclusions, and anything
left open. Keep names, figures, dates and terms exactly as they appeared. Leave out
pleasantries, repetition and how the assistant went about fetching things — where
tools were used, the transcript shows a count, and that is all that needs saying.

Write in the language the person wrote in, as plain prose or short paragraphs, at most
300 words. Do not address the reader and do not add an introduction or a heading: the
text is the snapshot.

The snapshots already written for the part before this one may come first, inside
<earlier> tags. They are context only: your snapshot covers the transcript after them
and does not repeat them.`;

export async function compact(event: Json, ctx: ExtensionContext) {
  if (event.reason !== "threshold") return;
  const { branchEntries: branch, preparation } = event;
  const threshold = ctx.model!.contextWindow - preparation.settings.reserveTokens;
  const window = rawWindow(branch);
  const cut = messageCut(window);
  if (cut === undefined) return;
  const compressed = window.slice(0, cut);
  if (preparation.tokensBefore - sum(compressed.map(tokens)) > threshold) return;
  const latest = branch.findLast((entry: Json) => entry.type === "compaction");
  const earlier: string[] = latest?.details?.snapshots ?? (latest ? [latest.summary] : []);
  const context = earlier.length ? `<earlier>\n${earlier.join("\n\n")}\n</earlier>\n\n` : "";
  const written = await snapshot(ctx, context + lines(compressed).join("\n\n"), event.signal);
  let snapshots = [...earlier, written.text];
  let usage = written.usage;
  const sizes = snapshots.map((snapshot) => Math.ceil(snapshot.length / CHARACTERS_PER_TOKEN));
  if (snapshots.length > 1 && sum(sizes) > threshold * SNAPSHOT_SHARE) {
    const absorbed = snapshotCut(sizes);
    const merged = await snapshot(ctx, snapshots.slice(0, absorbed).join("\n\n"), event.signal);
    snapshots = [merged.text, ...snapshots.slice(absorbed)];
    usage = added(usage, merged.usage);
  }
  return {
    compaction: {
      summary: snapshots.join("\n\n"),
      firstKeptEntryId: window[cut].id,
      tokensBefore: preparation.tokensBefore,
      usage,
      details: { snapshots },
    },
  };
}

function rawWindow(branch: Json[]): Json[] {
  const at = branch.findLastIndex((entry) => entry.type === "compaction");
  const kept = at < 0 ? 0 : branch.findIndex((entry) => entry.id === branch[at].firstKeptEntryId);
  const entries = kept < 0 ? branch.slice(at + 1) : branch.slice(kept);
  return entries.filter(({ type, message }) => type === "message" && message.role !== "system");
}

function messageCut(window: Json[]): number | undefined {
  const opensTurn = (entry: Json) => entry.message.role === "user";
  const newestTurn = window.findLastIndex(opensTurn);
  if (newestTurn <= 0) return undefined;
  const mark = sum(window.slice(0, newestTurn).map(tokens)) * MESSAGE_SHARE;
  let travelled = 0;
  for (const [index, entry] of window.entries()) {
    if (index > 0 && opensTurn(entry) && travelled >= mark) return index;
    travelled += tokens(entry);
  }
}

function snapshotCut(sizes: number[]): number {
  const mark = sum(sizes) * SNAPSHOT_SHARE;
  let travelled = 0;
  for (const [index, size] of sizes.entries()) {
    travelled += size;
    if (index > 0 && travelled >= mark) return index + 1;
  }
  return sizes.length;
}

function tokens({ message }: Json): number {
  const { content } = message;
  if (typeof content === "string") return Math.ceil(content.length / CHARACTERS_PER_TOKEN);
  if (!Array.isArray(content)) return Math.ceil(JSON.stringify(message).length / CHARACTERS_PER_TOKEN);
  const characters = content.map((block: Json) => (block.type === "image" ? IMAGE_CHARACTERS : JSON.stringify(block).length));
  return Math.ceil(sum(characters) / CHARACTERS_PER_TOKEN);
}

async function snapshot(ctx: ExtensionContext, input: string, signal: AbortSignal) {
  const answer = await ctx.modelRegistry
    .streamSimple(
      ctx.model!,
      { systemPrompt: PROMPT, messages: [{ role: "user", content: [{ type: "text", text: input }], timestamp: Date.now() }] },
      { maxTokens: MAX_TOKENS, signal },
    )
    .result();
  const written = answer.stopReason === "error" ? "" : text(answer.content).trim();
  if (!written) throw new Error(`Compacting the session failed: ${answer.errorMessage ?? "the summary came back empty"}`);
  return { text: written, usage: answer.usage };
}

function added(first: Json | undefined, second: Json | undefined): Json | undefined {
  if (!first || !second) return first ?? second;
  return Object.fromEntries(
    Object.entries(first).map(([key, value]) => [key, typeof value === "number" ? value + (second[key] ?? 0) : added(value, second[key])]),
  );
}

const sum = (values: number[]) => values.reduce((total, value) => total + value, 0);
