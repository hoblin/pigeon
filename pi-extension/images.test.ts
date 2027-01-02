import assert from "node:assert/strict";
import { test } from "node:test";

import { askToDescribeImages, cutOldestImages } from "./images.ts";

type Json = { [key: string]: any };

const LINE =
  "Describe what you found in this image before you read the next one. Older images leave the context; your description is what stays.";
const limited = (maxRequestBytes: number) => ({ model: { id: "m", input: ["text", "image"], inputLimits: { maxRequestBytes } } }) as any;
const unlimited = { model: { id: "m", input: ["text", "image"], inputLimits: {} } } as any;
const picture = (data: string) => ({ type: "image", data, mimeType: "image/jpeg" });
const entry = (id: string, message: Json) => ({ sourceEntry: { id, type: "message" }, messages: [message] });
const asked = (id: string, ...images: Json[]) =>
  entry(id, { role: "user", content: [{ type: "text", text: "Look" }, ...images] });
const reading = (id: string, path: string) =>
  entry(id, { role: "assistant", content: [{ type: "toolCall", id: `call-${id}`, name: "read", arguments: { path } }] });
const read = (id: string, content: Json[]) =>
  entry(id, { role: "toolResult", toolCallId: `call-${id}`, toolName: "read", content });
const turnEnd = (contextEntries: Json[], pendingMessages: Json[] = [], entries: Json[] = []) => ({
  entries,
  context: { contextEntries, llmMessages: contextEntries.flatMap((entry) => entry.messages), pendingMessages },
});

test("an image a tool returns is followed by the line asking to describe it, for a model with a request-size limit", () => {
  const event = { content: [{ type: "text", text: "Read image file [image/jpeg]" }, picture("abc")], structuredContent: { kept: true } };

  assert.deepEqual(askToDescribeImages(event, limited(1_000)), {
    content: [{ type: "text", text: "Read image file [image/jpeg]" }, picture("abc"), { type: "text", text: LINE }],
    structuredContent: { kept: true },
  });
});

test("a tool result without an image keeps its content", () => {
  assert.equal(askToDescribeImages({ content: [{ type: "text", text: "file text" }] }, limited(1_000)), undefined);
});

test("a model without a request-size limit reads images without the line", () => {
  assert.equal(askToDescribeImages({ content: [picture("abc")] }, unlimited), undefined);
});

const session = () => [
  asked("q1", picture("a".repeat(1_000))),
  reading("r1", "shots/one.png"),
  read("r1", [{ type: "text", text: "Read image file [image/png]" }, picture("b".repeat(1_000)), { type: "text", text: LINE }]),
  reading("r2", "shots/two.png"),
  read("r2", [picture("c".repeat(1_000))]),
  reading("r3", "shots/three.png"),
  read("r3", [picture("d".repeat(1_000))]),
];

test("a context over the limit loses its oldest images, from the top, until they add up to half the limit, and keeps its text", () => {
  const earlier = { type: "custom", customType: "other", data: {} };

  const result = cutOldestImages(turnEnd(session(), [], [earlier]), limited(4_000));

  assert.deepEqual(result, {
    entries: [
      earlier,
      {
        type: "context_edit",
        targetId: "q1",
        replacement: { content: [{ type: "text", text: "Look" }, { type: "text", text: "[Image out of context]" }] },
      },
      {
        type: "context_edit",
        targetId: "r1",
        replacement: {
          content: [
            { type: "text", text: "Read image file [image/png]" },
            { type: "text", text: "[Image out of context: shots/one.png]" },
            { type: "text", text: LINE },
          ],
        },
      },
    ],
  });
});

test("images already cut are not counted again, so the next cut starts at the oldest image still in context", () => {
  const [, , , ...rest] = session();
  const context = [asked("q1"), read("r1", [{ type: "text", text: "[Image out of context: shots/one.png]" }]), ...rest];

  const result = cutOldestImages(turnEnd(context), limited(1_000));

  assert.deepEqual(
    result?.entries.map((edit: Json) => [edit.targetId, edit.replacement.content]),
    [
      ["r2", [{ type: "text", text: "[Image out of context: shots/two.png]" }]],
      ["r3", [{ type: "text", text: "[Image out of context: shots/three.png]" }]],
    ],
  );
});

test("a context under the limit keeps every image", () => {
  assert.equal(cutOldestImages(turnEnd(session()), limited(100_000)), undefined);
});

test("photos waiting to be sent count toward the next request", () => {
  const waiting = [{ role: "user", content: [picture("e".repeat(2_000))] }];

  assert.equal(cutOldestImages(turnEnd(session(), waiting), limited(3_000))?.entries[0].targetId, "q1");
});

test("a model without a request-size limit keeps every image", () => {
  assert.equal(cutOldestImages(turnEnd(session()), unlimited), undefined);
});

test("a model that takes no images gets neither the line nor the cut", () => {
  const blind = { model: { id: "m", input: ["text"], inputLimits: { maxRequestBytes: 1_000 } } } as any;

  assert.equal(askToDescribeImages({ content: [picture("abc")] }, blind), undefined);
  assert.equal(cutOldestImages(turnEnd(session()), blind), undefined);
});

const targets = (result: Json | undefined) => result?.entries.map((edit: Json) => edit.targetId);

test("the cut counts bytes, not images, so one heavy image can make up the half alone", () => {
  const context = [asked("q1", picture("a".repeat(600))), asked("q2", picture("b".repeat(100))), asked("q3", picture("c".repeat(100)))];

  assert.deepEqual(targets(cutOldestImages(turnEnd(context), limited(1_000))), ["q1"]);
});

test("a turn that overshoots the limit by more than half is cut until the next request fits", () => {
  const context = ["q1", "q2", "q3", "q4"].map((id) => asked(id, picture(id.repeat(500))));

  assert.deepEqual(targets(cutOldestImages(turnEnd(context), limited(2_000))), ["q1", "q2", "q3"]);
});
