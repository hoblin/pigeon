import assert from "node:assert/strict";
import { test } from "node:test";

import { keepImagesUnderLimit } from "./images.ts";

type Json = { [key: string]: any };

const LINE =
  "Describe what you found in this image before you read the next one. Older images leave the context; your description is what stays.";
const picture = (data: string) => ({ type: "image", data, mimeType: "image/jpeg" });
let clock = 0;
const entry = (id: string, message: Json) => ({ sourceEntry: { id, type: "message" }, messages: [{ ...message, timestamp: ++clock }] });
const asked = (id: string, ...images: Json[]) =>
  entry(id, { role: "user", content: [{ type: "text", text: "Look" }, ...images] });
const reading = (id: string, path: string) =>
  entry(id, { role: "assistant", content: [{ type: "toolCall", id: `call-${id}`, name: "read", arguments: { path } }] });
const read = (id: string, content: Json[]) =>
  entry(id, { role: "toolResult", toolCallId: `call-${id}`, toolName: "read", content });
const messagesOf = (entries: Json[]) => entries.flatMap((entry) => entry.messages);

function extension(model: Json, projection: Json[] = []) {
  const handlers = new Map<string, (event: Json, ctx: Json) => any>();
  keepImagesUnderLimit({ on: (type: string, handler: any) => handlers.set(type, handler) } as any);
  const ctx = { model, sessionManager: { buildSessionProjection: () => ({ entries: projection }) } };
  return {
    toolResult: (event: Json) => handlers.get("tool_result")!(event, ctx),
    request: (messages: Json[] = messagesOf(projection)) => handlers.get("context_with_system")!({ messages }, ctx),
    turnEnd: (entries: Json[] = []) => handlers.get("turn_end")!({ entries }, ctx),
  };
}

const limited = (maxRequestBytes: number) => ({ id: "m", input: ["text", "image"], inputLimits: { maxRequestBytes } });
const unlimited = { id: "m", input: ["text", "image"], inputLimits: {} };
const blind = { id: "m", input: ["text"], inputLimits: { maxRequestBytes: 1_000 } };

test("an image a tool returns is followed by the line asking to describe it, for a model with a request-size limit", () => {
  const event = { content: [{ type: "text", text: "Read image file [image/jpeg]" }, picture("abc")], structuredContent: { kept: true } };

  assert.deepEqual(extension(limited(1_000)).toolResult(event), {
    content: [{ type: "text", text: "Read image file [image/jpeg]" }, picture("abc"), { type: "text", text: LINE }],
    structuredContent: { kept: true },
  });
});

test("a tool result without an image keeps its content", () => {
  assert.equal(extension(limited(1_000)).toolResult({ content: [{ type: "text", text: "file text" }] }), undefined);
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
const out = (path?: string) => ({ type: "text", text: path ? `[Image out of context: ${path}]` : "[Image out of context]" });
const targets = (result: Json | undefined) => result?.entries.map((edit: Json) => edit.targetId);

test("a request over the limit goes out without its oldest images, from the top, until they add up to half the limit, with its text kept", () => {
  const images = extension(limited(4_000), session());

  const sent = images.request().messages;

  assert.deepEqual(sent[0].content, [{ type: "text", text: "Look" }, out()]);
  assert.deepEqual(sent[2].content, [{ type: "text", text: "Read image file [image/png]" }, out("shots/one.png"), { type: "text", text: LINE }]);
  assert.deepEqual(sent[4].content, [picture("c".repeat(1_000))]);
  assert.deepEqual(sent[6].content, [picture("d".repeat(1_000))]);
});

test("an image read again later stays in the request where the session keeps it", () => {
  const same = picture("s".repeat(1_000));
  const images = extension(limited(3_000), [reading("r1", "a.png"), read("r1", [same]), reading("r2", "b.png"), read("r2", [picture("t".repeat(1_000))]), reading("r3", "a.png"), read("r3", [same])]);

  const sent = images.request().messages;

  assert.deepEqual(sent[1].content, [out("a.png")]);
  assert.deepEqual(sent[5].content, [same]);
});

test("the cut a request went out with is stored in the session at the end of its turn, after what others proposed", () => {
  const images = extension(limited(4_000), session());
  const earlier = { type: "custom", customType: "other", data: {} };

  images.request();

  assert.deepEqual(images.turnEnd([earlier]), {
    entries: [
      earlier,
      { type: "context_edit", targetId: "q1", replacement: { content: [{ type: "text", text: "Look" }, out()] } },
      {
        type: "context_edit",
        targetId: "r1",
        replacement: { content: [{ type: "text", text: "Read image file [image/png]" }, out("shots/one.png"), { type: "text", text: LINE }] },
      },
    ],
  });
  assert.equal(images.turnEnd(), undefined);
});

test("a cut not yet stored is stored once, however many requests went out with it", () => {
  const images = extension(limited(4_000), session());

  images.request();
  images.request();

  assert.deepEqual(targets(images.turnEnd()), ["q1", "r1"]);
});

test("a photo sent to an idle session is counted before its first request", () => {
  const history = [asked("q1", picture("a".repeat(3_000))), asked("q2", picture("b".repeat(1_000)))];
  const images = extension(limited(5_000), history);
  const photo = { role: "user", content: [{ type: "text", text: "And this?" }, picture("e".repeat(1_500))], timestamp: ++clock };

  assert.equal(images.request(), undefined);
  images.request([...messagesOf(history), photo]);

  assert.deepEqual(targets(images.turnEnd()), ["q1"]);
});

test("images already cut are not counted again, so the next cut starts at the oldest image still in context", () => {
  const [, , , ...rest] = session();
  const images = extension(limited(1_000), [asked("q1"), read("r1", [out("shots/one.png")]), ...rest]);

  images.request();

  assert.deepEqual(targets(images.turnEnd()), ["r2", "r3"]);
});

test("the cut counts bytes, not images, so one heavy image can make up the half alone", () => {
  const images = extension(limited(1_000), [asked("q1", picture("a".repeat(600))), asked("q2", picture("b".repeat(100))), asked("q3", picture("c".repeat(100)))]);

  images.request();

  assert.deepEqual(targets(images.turnEnd()), ["q1"]);
});

test("a request over the limit by more than half is cut until it fits", () => {
  const images = extension(limited(2_000), ["q1", "q2", "q3", "q4"].map((id) => asked(id, picture(id.repeat(500)))));

  images.request();

  assert.deepEqual(targets(images.turnEnd()), ["q1", "q2", "q3"]);
});

test("a request under the limit goes out whole and stores nothing", () => {
  const images = extension(limited(100_000), session());

  assert.equal(images.request(), undefined);
  assert.equal(images.turnEnd(), undefined);
});

for (const [kind, model] of [["without a request-size limit", unlimited], ["that takes no images", blind]] as const) {
  test(`a model ${kind} gets neither the line nor the cut`, () => {
    const images = extension(model, session());

    assert.equal(images.toolResult({ content: [picture("abc")] }), undefined);
    assert.equal(images.request(), undefined);
  });
}
