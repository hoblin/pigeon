import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import pigeon from "./pigeon.ts";

type Json = { [key: string]: any };

const repo = join(import.meta.dirname, "..");
const binary = process.env.PIGEOND ?? join(repo, "core/target/debug/pigeond");

function freePort(): Promise<number> {
  return new Promise((resolve) => {
    const probe = createServer().listen(0, "127.0.0.1", () => {
      const { port } = probe.address() as { port: number };
      probe.close(() => resolve(port));
    });
  });
}

function sessions(port: number): Promise<Json[]> {
  return new Promise((resolve) => {
    const socket = new WebSocket(`ws://127.0.0.1:${port}`);
    socket.onopen = () => socket.send(JSON.stringify({ id: 1, cmd: "sessions" }));
    socket.onmessage = ({ data }) => {
      const reply = JSON.parse(data);
      if (reply.id !== 1) return;
      socket.close();
      resolve(reply.directories.flatMap((directory: Json) => directory.sessions));
    };
    socket.onerror = () => resolve([]);
  });
}

async function listening(socket: string, signal: AbortSignal): Promise<void> {
  while (!signal.aborted) {
    const accepted = await new Promise<boolean>((resolve) => {
      const probe = connect(socket, () => resolve(true)).on("error", () => resolve(false));
      probe.on("connect", () => probe.end());
    });
    if (accepted) return;
    await new Promise((wake) => setTimeout(wake, 20));
  }
}

async function session(port: number, id: string, signal: AbortSignal): Promise<Json> {
  while (!signal.aborted) {
    const found = (await sessions(port)).find((session) => session.id === id);
    if (found) return found;
    await new Promise((wake) => setTimeout(wake, 20));
  }
  return {};
}

test("a Pi in a terminal shows on the phone as a terminal session and lists itself to its own agent", async (t) => {
  const root = mkdtempSync(join(tmpdir(), "pg-"));
  const port = await freePort();
  const daemon = spawn(
    binary,
    [
      "--port", `${port}`,
      "--pi", join(repo, "core/stand-in/pi"),
      "--tailscale", join(repo, "core/stand-in/tailscale"),
      "--session-dir", join(root, "sessions"),
      "--socket", join(root, "pigeon.sock"),
    ],
    { stdio: ["ignore", "ignore", "inherit"] },
  );
  const exited = once(daemon, "exit").then(([code]) => assert.fail(`pigeond exited with ${code}`));
  const handlers = new Map<string, Function[]>();
  const tools = new Map<string, Json>();
  const ctx = { mode: "tui", cwd: root, ui: {}, sessionManager: { getSessionId: () => "terminal-1" } };
  const pi = {
    on: (type: string, handler: Function) => handlers.set(type, [...(handlers.get(type) ?? []), handler]),
    registerTool: (tool: Json) => tools.set(tool.name, tool),
    registerCommand: () => {},
    getSessionName: () => "In the terminal",
  };
  t.after(() => {
    handlers.get("session_shutdown")!.forEach((handler) => handler({}, ctx));
    daemon.removeAllListeners().kill();
    rmSync(root, { recursive: true, force: true });
  });

  await Promise.race([listening(join(root, "pigeon.sock"), t.signal), exited]);
  pigeon(pi as any, { PIGEON_SOCKET: join(root, "pigeon.sock") });
  handlers.get("session_start")!.forEach((handler) => handler({ reason: "startup" }, ctx));

  const terminal = await Promise.race([session(port, "terminal-1", t.signal), exited]);
  const listed = await tools.get("list_sessions")!.execute("call-1", {}, undefined, undefined, ctx);

  assert.equal(terminal.terminal, true);
  assert.equal(terminal.name, "In the terminal");
  assert.deepEqual(listed.content, [
    { type: "text", text: `${terminal.agent_name} (you) · In the terminal · ${root} · in a terminal\nidle` },
  ]);
});
