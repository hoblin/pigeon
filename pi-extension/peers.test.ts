import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, test } from "node:test";

import { peerTools } from "./peers.ts";

type Json = { [key: string]: any };

const servers: Server[] = [];
const ctx = { sessionManager: { getSessionId: () => "current" } };

afterEach(() => servers.splice(0).forEach((server) => server.close()));

async function pigeond(reply: string) {
  const path = join(mkdtempSync(join(tmpdir(), "pigeon-")), "pigeon.sock");
  const requests: Json[] = [];
  const server = createServer((socket) => {
    socket.setEncoding("utf8");
    socket.on("data", (line: string) => {
      requests.push(JSON.parse(line));
      socket.end(reply);
    });
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(path, resolve));
  return { path, requests };
}

function tool(path: string, name: string): Json {
  return peerTools(path).find((tool) => tool.name === name)!;
}

test("listing sessions tells pigeond which session asks", async () => {
  const { path, requests } = await pigeond('{"text":"pigeon-amber-otter · Refactor"}\n');

  const result = await tool(path, "list_sessions").execute("call-1", {}, undefined, undefined, ctx);

  assert.deepEqual(requests, [{ type: "list", from: "current" }]);
  assert.deepEqual(result.content, [{ type: "text", text: "pigeon-amber-otter · Refactor" }]);
});

test("sending a message names the sender and the session it goes to", async () => {
  const { path, requests } = await pigeond('{"text":"Sent."}\n');

  const result = await tool(path, "send_to_session").execute(
    "call-1",
    { session_name: "pigeon-amber-otter", message: "Is the build green?" },
    undefined,
    undefined,
    ctx,
  );

  assert.deepEqual(requests, [
    { type: "send", from: "current", session_name: "pigeon-amber-otter", message: "Is the build green?" },
  ]);
  assert.deepEqual(result.content, [{ type: "text", text: "Sent." }]);
});

test("a message pigeond cannot deliver fails the tool with its reason", async () => {
  const { path } = await pigeond('{"error":"no session is named nobody; list_sessions gives the names"}\n');

  await assert.rejects(
    tool(path, "send_to_session").execute("call-1", { session_name: "nobody", message: "hi" }, undefined, undefined, ctx),
    /^Error: no session is named nobody/,
  );
});

test("each session tool asks pigeond for its own request, from the calling session", async () => {
  const calls: [string, Json, Json][] = [
    [
      "start_session",
      { cwd: "../site", message: "/skill:review", model: "anthropic/opus" },
      { type: "start", from: "current", cwd: "../site", message: "/skill:review", model: "anthropic/opus" },
    ],
    ["stop_session", { session_name: "site-sunny-panda" }, { type: "stop", from: "current", session_name: "site-sunny-panda" }],
    ["close_session", { session_name: "site-sunny-panda" }, { type: "close", from: "current", session_name: "site-sunny-panda" }],
    ["peek_session", { session_name: "site-sunny-panda" }, { type: "peek", from: "current", session_name: "site-sunny-panda" }],
    ["wait_for_session", { session_name: "site-sunny-panda" }, { type: "wait", from: "current", session_name: "site-sunny-panda" }],
    [
      "answer_question",
      { session_name: "site-sunny-panda", cancel: true },
      { type: "answer", from: "current", session_name: "site-sunny-panda", cancel: true },
    ],
  ];

  for (const [name, params, request] of calls) {
    const { path, requests } = await pigeond('{"text":"Done."}\n');

    const result = await tool(path, name).execute("call-1", params, undefined, undefined, ctx);

    assert.deepEqual(requests, [request], name);
    assert.deepEqual(result.content, [{ type: "text", text: "Done." }], name);
  }
});

test("the model cannot send a request as another session or turn it into another request", async () => {
  const { path, requests } = await pigeond('{"text":"Done."}\n');

  await tool(path, "wait_for_session").execute(
    "call-1",
    { session_name: "site-sunny-panda", from: "someone-else", type: "close" },
    undefined,
    undefined,
    ctx,
  );

  assert.deepEqual(requests, [{ type: "wait", from: "current", session_name: "site-sunny-panda" }]);
});
