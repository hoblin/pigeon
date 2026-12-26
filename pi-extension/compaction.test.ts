import assert from "node:assert/strict";
import { test } from "node:test";

import { compact } from "./compaction.ts";

type Json = { [key: string]: any };

const work = { type: "toolCall", id: "call", name: "bash", arguments: { command: "x".repeat(4_000) } };
const person = (n: number, ...content: Json[]) => ({
  type: "message",
  id: `q${n}`,
  message: { role: "user", content: content.length ? content : `Q${n}` },
});
const reply = (n: number) => ({
  type: "message",
  id: `a${n}`,
  message: { role: "assistant", content: [{ type: "text", text: `A${n}` }, work] },
});
const turns = (...numbers: number[]) => numbers.flatMap((n) => [person(n), reply(n)]);
const compaction = (firstKeptEntryId: string, summary: string, details?: Json) => ({
  type: "compaction",
  id: "compaction",
  firstKeptEntryId,
  summary,
  details,
});
const usage = (input: number) => ({ input, output: 10, totalTokens: input + 10, cost: { input: 0.5, total: 0.5 } });

function stand(...answers: string[]) {
  const requests: Json[] = [];
  const ctx: Json = {
    model: { provider: "stand-in", id: "stand-in", contextWindow: 100_000 },
    modelRegistry: {
      streamSimple: (model: Json, context: Json, options: Json) => {
        requests.push({ model, context, options });
        const answer = answers.shift();
        return {
          result: async () => ({
            stopReason: "stop",
            content: answer ? [{ type: "text", text: answer }] : [],
            usage: usage(100 * requests.length),
          }),
        };
      },
    },
  };
  return { ctx, requests };
}

const compactionEvent = (branchEntries: Json[], reason = "threshold", tokensBefore = 84_000) => ({
  reason,
  branchEntries,
  signal: new AbortController().signal,
  preparation: { tokensBefore, settings: { reserveTokens: 16_384 } },
});

test("a threshold compaction summarises the older half of what precedes the newest question, cut where the person spoke", async () => {
  const { ctx, requests } = stand("Snapshot");
  const event = compactionEvent(turns(1, 2, 3, 4, 5));

  const result = await compact(event, ctx as any);

  assert.deepEqual(result, {
    compaction: {
      summary: "Snapshot",
      firstKeptEntryId: "q3",
      tokensBefore: 84_000,
      usage: usage(100),
      details: { snapshots: ["Snapshot"] },
    },
  });
  const [request] = requests;
  assert.equal(request.model, ctx.model);
  assert.match(request.context.systemPrompt, /at most\n300 words/);
  assert.deepEqual(request.context.messages[0].content, [
    { type: "text", text: "Person: Q1\n\nAssistant: A1\n\n[1 tool call]\n\nPerson: Q2\n\nAssistant: A2\n\n[1 tool call]" },
  ]);
  assert.equal(request.options.maxTokens, 1_500);
  assert.equal(request.options.signal, event.signal);
});

test("the newest turn always travels raw, so a single turn is left to Pi", async () => {
  const { ctx, requests } = stand("Snapshot");

  assert.equal(await compact(compactionEvent(turns(1)), ctx as any), undefined);
  assert.deepEqual(requests, []);
});

test("a cut that would leave the context over the threshold is left to Pi", async () => {
  const { ctx, requests } = stand("Snapshot");

  assert.equal(await compact(compactionEvent(turns(1, 2, 3, 4, 5), "threshold", 90_000), ctx as any), undefined);
  assert.deepEqual(requests, []);
});

for (const reason of ["manual", "overflow"]) {
  test(`Pi keeps its own ${reason} compaction`, async () => {
    const { ctx, requests } = stand("Snapshot");

    assert.equal(await compact(compactionEvent(turns(1, 2, 3, 4, 5), reason), ctx as any), undefined);
    assert.deepEqual(requests, []);
  });
}

test("system messages neither move the cut nor reach the summary", async () => {
  const system = { type: "message", id: "s", message: { role: "system", content: "x".repeat(40_000) } };
  const { ctx, requests } = stand("Snapshot");

  const result = await compact(compactionEvent([system, ...turns(1, 2, 3, 4, 5)]), ctx as any);

  assert.equal(result?.compaction.firstKeptEntryId, "q3");
  assert.doesNotMatch(requests[0].context.messages[0].content[0].text, /xxx/);
});

test("a later compaction summarises from the earlier one's kept boundary, reading the earlier snapshots, and adds its own after them", async () => {
  const { ctx, requests } = stand("New");
  const branch = [...turns(1, 2, 3, 4, 5), compaction("q3", "Old", { snapshots: ["Old"] }), ...turns(6)];

  const result = await compact(compactionEvent(branch), ctx as any);

  assert.equal(result?.compaction.firstKeptEntryId, "q5");
  assert.equal(result?.compaction.summary, "Old\n\nNew");
  assert.deepEqual(result?.compaction.details, { snapshots: ["Old", "New"] });
  assert.equal(
    requests[0].context.messages[0].content[0].text,
    "<earlier>\nOld\n</earlier>\n\nPerson: Q3\n\nAssistant: A3\n\n[1 tool call]\n\nPerson: Q4\n\nAssistant: A4\n\n[1 tool call]",
  );
});

test("a kept boundary missing from the branch keeps only what follows the compaction", async () => {
  const { ctx, requests } = stand("New");
  const branch = [...turns(1, 2), compaction("gone", "Old", { snapshots: ["Old"] }), ...turns(6, 7)];

  const result = await compact(compactionEvent(branch), ctx as any);

  assert.equal(result?.compaction.firstKeptEntryId, "q7");
  assert.match(requests[0].context.messages[0].content[0].text, /<\/earlier>\n\nPerson: Q6\n\nAssistant: A6/);
});

test("Pi's own earlier summary is kept as the oldest snapshot", async () => {
  const { ctx } = stand("New");
  const branch = [...turns(1, 2, 3, 4, 5), compaction("q3", "Pi's summary", { readFiles: [] }), ...turns(6)];

  const result = await compact(compactionEvent(branch), ctx as any);

  assert.deepEqual(result?.compaction.details, { snapshots: ["Pi's summary", "New"] });
});

test("snapshots that outgrow their share of the threshold merge, oldest first, into one, and both calls count as usage", async () => {
  const { ctx, requests } = stand("New", "Merged");
  ctx.model.contextWindow = 16_384 + 100;
  const branch = [...turns(1, 2), compaction("q2", "", { snapshots: ["a".repeat(200), "b".repeat(200)] }), ...turns(3)];

  const result = await compact(compactionEvent(branch, "threshold", 1_000), ctx as any);

  assert.deepEqual(result?.compaction.details, { snapshots: ["Merged", "New"] });
  assert.equal(requests[1].context.messages[0].content[0].text, `${"a".repeat(200)}\n\n${"b".repeat(200)}`);
  assert.deepEqual(result?.compaction.usage, { input: 300, output: 20, totalTokens: 320, cost: { input: 1, total: 1 } });
});

test("an image counts at a fixed size, not by its data", async () => {
  const photo = { type: "image", data: "x".repeat(400_000), mimeType: "image/jpeg" };
  const { ctx } = stand("Snapshot");

  const branch = [...turns(1, 2, 3, 4, 5), person(6, photo), reply(6), ...turns(7)];

  const result = await compact(compactionEvent(branch), ctx as any);

  assert.equal(result?.compaction.firstKeptEntryId, "q5");
});

test("a failed summary raises, so Pi compacts on its own", async () => {
  const { ctx } = stand();
  ctx.modelRegistry.streamSimple = () => ({
    result: async () => ({ stopReason: "error", errorMessage: "rate limited", content: [] }),
  });

  await assert.rejects(compact(compactionEvent(turns(1, 2, 3, 4, 5)), ctx as any), /Compacting the session failed: rate limited/);
});

test("an empty summary raises, so Pi compacts on its own", async () => {
  const { ctx } = stand();

  await assert.rejects(compact(compactionEvent(turns(1, 2, 3, 4, 5)), ctx as any), /the summary came back empty/);
});
