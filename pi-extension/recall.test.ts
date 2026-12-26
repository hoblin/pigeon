import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { createServer, Socket, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, test } from "node:test";

import { recallTools } from "./recall.ts";

type Json = { [key: string]: any };

const servers: Server[] = [];
const ctx = { sessionManager: { getSessionId: () => "current" } };

afterEach(() => servers.splice(0).forEach((server) => server.close()));

async function pigeond(reply: (request: Json) => string) {
  const path = join(mkdtempSync(join(tmpdir(), "pigeon-")), "pigeon.sock");
  const requests: Json[] = [];
  const server = createServer((socket) => {
    let pending = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk: string) => {
      pending += chunk;
      if (!pending.includes("\n")) return;
      const request = JSON.parse(pending);
      requests.push(request);
      socket.end(reply(request));
    });
    socket.resume();
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(path, resolve));
  return { path, requests };
}

function tool(path: string | undefined, name: string) {
  return recallTools(path).find((tool) => tool.name === name)! as Json;
}

test("search asks pigeond with the keywords and leaves the current session out", async () => {
  const { path, requests } = await pigeond(() => '{"text":"a hit"}\n');

  const result = await tool(path, "search_sessions").execute("call-1", { keywords: "socket" }, undefined, undefined, ctx);

  assert.deepEqual(requests, [{ type: "search", keywords: "socket", except: "current" }]);
  assert.deepEqual(result.content, [{ type: "text", text: "a hit" }]);
});

test("read asks pigeond for the session at a line", async () => {
  const { path, requests } = await pigeond(() => '{"text":"the turns"}\n');

  const result = await tool(path, "read_session").execute("call-1", { session_id: "old", line: 42 });

  assert.deepEqual(requests, [{ type: "read", session_id: "old", line: 42 }]);
  assert.deepEqual(result.content, [{ type: "text", text: "the turns" }]);
});

test("the client keeps its socket open at least until pigeond has the request", async (t) => {
  const { path, requests } = await pigeond(() => '{"text":"the turns"}\n');
  const end = Socket.prototype.end;
  const endedUnheard: boolean[] = [];
  t.mock.method(Socket.prototype, "end", function (this: Socket, ...args: any[]) {
    endedUnheard.push(requests.length === 0);
    return end.apply(this, args as any);
  });

  await tool(path, "read_session").execute("call-1", { session_id: "old", line: 1 });

  assert.ok(!endedUnheard.includes(true), "a socket was ended before pigeond had the request");
});

test("an error from pigeond fails the tool call with it", async () => {
  const { path } = await pigeond(() => '{"error":"no session old"}\n');

  await assert.rejects(tool(path, "read_session").execute("call-1", { session_id: "old", line: 1 }), /^Error: no session old$/);
});

test("a pigeond that closes without answering fails the tool call", async () => {
  const { path } = await pigeond(() => "");

  await assert.rejects(tool(path, "read_session").execute("call-1", { session_id: "old", line: 1 }), /closed without an answer/);
});

test("a pigeond that is not running fails the tool call with its socket", async () => {
  const path = join(mkdtempSync(join(tmpdir(), "pigeon-")), "pigeon.sock");

  await assert.rejects(tool(path, "read_session").execute("call-1", { session_id: "old", line: 1 }), new RegExp(`pigeond at ${path}: .*ENOENT`));
});

test("without a socket the tool call says pigeond is out of reach", async () => {
  await assert.rejects(tool(undefined, "search_sessions").execute("call-1", { keywords: "x" }, undefined, undefined, ctx), /out of reach/);
});
