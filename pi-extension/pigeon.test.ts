import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, test, type TestContext } from "node:test";

import pigeon, { socketPath } from "./pigeon.ts";

type Json = { [key: string]: any };

class Pigeond {
  records: Json[] = [];
  socket?: Socket;
  connections = 0;
  path: string;
  private server: Server;
  private waiting: (() => void)[] = [];

  constructor(path: string) {
    this.path = path;
    this.server = createServer((socket) => {
      this.socket = socket;
      this.connections += 1;
      let buffered = "";
      socket.setEncoding("utf8");
      socket.on("data", (chunk: string) => {
        buffered += chunk;
        const lines = buffered.split("\n");
        buffered = lines.pop()!;
        this.records.push(...lines.map((line) => JSON.parse(line)));
        this.waiting.splice(0).forEach((wake) => wake());
      });
    });
  }

  listen() {
    return new Promise<void>((resolve) => this.server.listen(this.path, resolve));
  }

  stop() {
    this.socket?.destroy();
    return new Promise<void>((resolve) => this.server.close(() => resolve()));
  }

  send(record: Json) {
    this.socket!.write(JSON.stringify(record) + "\n");
  }

  async next(wanted: (record: Json) => boolean): Promise<Json> {
    for (;;) {
      const found = this.records.find(wanted);
      if (found) return found;
      await new Promise<void>((wake) => this.waiting.push(wake));
    }
  }

  async call(command: Json): Promise<Json> {
    this.send(command);
    return this.next((record) => record.type === "response" && record.id === command.id);
  }
}

class Pi {
  handlers = new Map<string, ((event: Json, ctx: Json) => unknown)[]>();
  sent: { content: unknown; options?: Json }[] = [];
  idle = true;
  aborted = false;
  dialogs: { method: string; args: unknown[]; signal?: AbortSignal; resolve: (value: unknown) => void }[] = [];
  commands = new Map<string, Json>();
  executed: string[][] = [];
  execution = { stdout: "", stderr: "", code: 0 };
  notices: [string, string][] = [];
  screen?: Json;
  sessionName?: string = "In the terminal";
  tools = new Map<string, Json>();
  branch: Json[] = [];
  models: Json[] = [];
  requests: Json[] = [];
  answer: Json = { stopReason: "toolUse", content: [] };
  ui: Json = {
    notify: (message: string, level: string) => this.notices.push([message, level]),
    custom: (factory: Function) =>
      new Promise<void>((resolve) => {
        this.screen = factory({}, {}, {}, resolve);
      }),
  };
  originals: Json;
  ctx: Json;

  constructor(mode = "tui") {
    for (const method of ["select", "confirm", "input"]) {
      this.ui[method] = (title: string, detail: unknown, options: Json) =>
        new Promise((resolve) => {
          this.dialogs.push({ method, args: [title, detail], signal: options.signal, resolve });
          options.signal.addEventListener("abort", () => resolve(undefined));
        });
    }
    this.ui.editor = (title: string, prefill: unknown) =>
      new Promise((resolve) => this.dialogs.push({ method: "editor", args: [title, prefill], resolve }));
    this.originals = { ...this.ui };
    this.ctx = {
      mode,
      cwd: "/work/project",
      ui: this.ui,
      model: { provider: "stand-in", id: "stand-in", api: "anthropic-messages", input: ["text"] },
      isIdle: () => this.idle,
      abort: () => {
        this.aborted = true;
      },
      sessionManager: {
        getSessionId: () => "tui",
        getSessionFile: () => "/sessions/tui.jsonl",
        buildSessionContext: () => ({ messages: [{ role: "user", content: "before" }] }),
        getBranch: () => this.branch,
      },
      modelRegistry: {
        find: (provider: string, id: string) =>
          this.models.find((model) => model.provider === provider && model.id === id),
        streamSimple: (model: Json, context: Json, options: Json) => {
          this.requests.push({ model, context, options });
          return { result: async () => this.answer };
        },
      },
    };
  }

  on(type: string, handler: (event: Json, ctx: Json) => unknown) {
    this.handlers.set(type, [...(this.handlers.get(type) ?? []), handler]);
  }

  async emit(type: string, event: Json = {}) {
    for (const handler of this.handlers.get(type) ?? []) await handler({ type, ...event }, this.ctx);
  }

  sendUserMessage(content: unknown, options?: Json) {
    this.sent.push({ content, options });
  }

  getSessionName() {
    return this.sessionName;
  }

  setSessionName(name: string) {
    this.sessionName = name;
    this.emit("session_info_changed", { name });
  }

  registerTool(tool: Json) {
    this.tools.set(tool.name, tool);
  }

  getThinkingLevel() {
    return "medium";
  }

  registerCommand(name: string, command: Json) {
    this.commands.set(name, command);
  }

  async exec(command: string, args: string[]) {
    this.executed.push([command, ...args]);
    return this.execution;
  }

  run(command: string) {
    return this.commands.get(command)!.handler("", this.ctx);
  }
}

let pigeonds: Pigeond[] = [];
let pis: Pi[] = [];

afterEach(async () => {
  pis.forEach((pi) => pi.emit("session_shutdown"));
  await Promise.all(pigeonds.map((pigeond) => pigeond.stop()));
  pigeonds = [];
  pis = [];
});

async function bridged(mode = "tui") {
  const pigeond = new Pigeond(join(mkdtempSync(join(tmpdir(), "pigeon-")), "pigeon.sock"));
  await pigeond.listen();
  const pi = new Pi(mode);
  pigeon(pi as any, { PIGEON_SOCKET: pigeond.path });
  pi.emit("session_start", { reason: "startup" });
  pigeonds.push(pigeond);
  pis.push(pi);
  return { pigeond, pi };
}

function clocked(t: TestContext) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const timers = t.mock.method(globalThis, "setTimeout");
  return {
    async retry(): Promise<number> {
      while (timers.mock.callCount() === 0) await new Promise((wake) => setImmediate(wake));
      const delay = timers.mock.calls[0].arguments[1] as number;
      t.mock.timers.tick(delay);
      return delay;
    },
  };
}

async function joined(mode = "tui") {
  const bridge = await bridged(mode);
  await bridge.pigeond.next((record) => record.type === "session");
  return bridge;
}

test("an interactive pi joins pigeond with its session header", async () => {
  const { pigeond } = await bridged();

  const header = await pigeond.next((record) => record.type === "session");

  assert.equal(header.id, "tui");
  assert.equal(header.cwd, "/work/project");
  assert.equal(header.name, "In the terminal");
});

test("a pi that is not interactive stays away from pigeond", async () => {
  const { pigeond } = await bridged("rpc");
  const tui = new Pi("tui");
  pis.push(tui);
  pigeon(tui as any, { PIGEON_SOCKET: pigeond.path });
  tui.emit("session_start", { reason: "startup" });

  await pigeond.next((record) => record.type === "session");

  assert.equal(pigeond.connections, 1);
});

test("session events reach pigeond in the shape of Pi's RPC stream", async () => {
  const { pigeond, pi } = await joined();

  pi.emit("agent_start");
  pi.emit("turn_end", { context: { contextMessages: [] } });
  pi.emit("message_update", {
    message: { role: "assistant", usage: { totalTokens: 7 } },
    assistantMessageEvent: {
      type: "toolcall_start",
      contentIndex: 0,
      partial: { content: [{ type: "toolCall", id: "call-1", name: "bash" }] },
    },
  });
  const update = await pigeond.next((record) => record.type === "message_update");

  assert.ok(pigeond.records.some((record) => record.type === "agent_start"));
  assert.ok(!pigeond.records.some((record) => record.type === "turn_end"));
  assert.deepEqual(update, {
    type: "message_update",
    usage: { totalTokens: 7 },
    assistantMessageEvent: { type: "toolcall_start", contentIndex: 0, id: "call-1", toolName: "bash" },
  });
});

test("compaction in the terminal is announced as it starts and ends", async () => {
  const { pigeond, pi } = await joined();

  pi.emit("session_before_compact");
  const during = await pigeond.call({ id: "1", type: "get_state" });
  pi.emit("session_compact");
  const ended = await pigeond.next((record) => record.type === "compaction_end");

  assert.ok(pigeond.records.some((record) => record.type === "compaction_start"));
  assert.equal(during.data.isCompacting, true);
  assert.equal(during.data.isStreaming, false);
  assert.equal(ended.type, "compaction_end");
});

test("a compaction that fails in the terminal ends with its error", async () => {
  const { pigeond, pi } = await joined();

  pi.emit("session_before_compact");
  pi.emit("session_compact_failed", { reason: "manual", errorMessage: "terminated" });
  const ended = await pigeond.next((record) => record.type === "compaction_end");

  assert.equal(ended.errorMessage, "terminated");
});

test("a prompt from the phone starts a run in the terminal with its images", async () => {
  const { pigeond, pi } = await joined();
  const image = { type: "image", data: "aGk=", mimeType: "image/png" };

  const reply = await pigeond.call({ id: "1", type: "prompt", message: "look", images: [image] });

  assert.deepEqual(reply, {
    type: "response",
    command: "prompt",
    id: "1",
    success: true,
    data: { disposition: "started" },
  });
  assert.deepEqual(pi.sent, [
    { content: [{ type: "text", text: "look" }, image], options: { expandPromptTemplates: true } },
  ]);
});

test("steer and follow-up queue while the terminal is busy, and a prompt is refused", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;

  const steer = await pigeond.call({ id: "1", type: "steer", message: "this instead" });
  const followUp = await pigeond.call({ id: "2", type: "follow_up", message: "then this" });
  const prompt = await pigeond.call({ id: "3", type: "prompt", message: "now" });

  assert.equal(steer.data.disposition, "queued");
  assert.equal(followUp.data.disposition, "queued");
  assert.deepEqual(
    pi.sent.map((sent) => sent.options?.deliverAs),
    ["steer", "followUp"],
  );
  assert.equal(prompt.success, false);
  assert.equal(prompt.error, "Agent is already processing");
});

test("a prompt with a streaming behaviour queues while the terminal is busy", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;

  const prompt = await pigeond.call({ id: "1", type: "prompt", message: "from a peer", streamingBehavior: "followUp" });

  assert.equal(prompt.data.disposition, "queued");
  assert.deepEqual(pi.sent.map((sent) => sent.options?.deliverAs), ["followUp"]);
  assert.deepEqual(pigeond.records.findLast((record) => record.type === "queue_update"), {
    type: "queue_update",
    steering: [],
    followUp: ["from a peer"],
  });
});

test("the queue shows each steer and follow-up from the phone until the terminal takes it", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;
  const queues = () => pigeond.records.filter((record) => record.type === "queue_update");

  await pigeond.call({ id: "1", type: "steer", message: "this instead" });
  await pigeond.call({ id: "2", type: "follow_up", message: "then this" });
  const image = { type: "image", data: "aGk=", mimeType: "image/png" };
  await pigeond.call({ id: "3", type: "steer", message: "and this", images: [image] });
  pi.emit("message_start", { message: { role: "user", content: [{ type: "text", text: "this instead" }] } });
  pi.emit("message_start", { message: { role: "assistant", content: [] } });
  pi.emit("message_start", { message: { role: "user", content: [{ type: "text", text: "and this" }, image] } });
  pi.emit("message_start", { message: { role: "user", content: "then this" } });
  await pigeond.next(() => queues().length === 6);

  assert.deepEqual(
    queues().map(({ steering, followUp }) => ({ steering, followUp })),
    [
      { steering: ["this instead"], followUp: [] },
      { steering: ["this instead"], followUp: ["then this"] },
      { steering: ["this instead", "and this"], followUp: ["then this"] },
      { steering: ["and this"], followUp: ["then this"] },
      { steering: [], followUp: ["then this"] },
      { steering: [], followUp: [] },
    ],
  );
});

test("the queue empties once the run settles, whatever Pi did with what was left", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;
  await pigeond.call({ id: "1", type: "steer", message: "/fix-tests" });

  pi.emit("agent_settled", { aborted: true });
  const emptied = await pigeond.next((record) => record.type === "queue_update" && record.steering.length === 0);

  assert.deepEqual(emptied.followUp, []);
});

test("a user message the phone never queued leaves the queue alone", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;
  await pigeond.call({ id: "1", type: "steer", message: "this instead" });

  pi.emit("message_start", { message: { role: "user", content: "typed in the terminal" } });
  await pigeond.call({ id: "2", type: "get_state" });

  assert.equal(pigeond.records.filter((record) => record.type === "queue_update").length, 1);
});

test("abort from the phone stops the run in the terminal and replies once it has settled", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;

  const reply = pigeond.call({ id: "1", type: "abort" });
  await pigeond.call({ id: "2", type: "get_state" });
  const early = pigeond.records.some((record) => record.type === "response" && record.id === "1");
  pi.idle = true;
  pi.emit("agent_settled", { aborted: true });

  assert.equal((await reply).success, true);
  assert.equal(early, false);
  assert.equal(pi.aborted, true);
});

test("a reply to a command from before pigeond restarted is not sent to the new pigeond", async (t) => {
  const clock = clocked(t);
  const { pigeond, pi } = await joined();
  pi.idle = false;
  pigeond.send({ id: "1", type: "abort" });
  await pigeond.call({ id: "2", type: "get_state" });
  await pigeond.stop();
  const restarted = new Pigeond(pigeond.path);
  pigeonds.push(restarted);
  await restarted.listen();
  await clock.retry();
  await restarted.next((record) => record.type === "session");

  pi.idle = true;
  pi.emit("agent_settled", { aborted: true });
  const state = await restarted.call({ id: "2", type: "get_state" });

  assert.equal(state.command, "get_state");
  assert.ok(!restarted.records.some((record) => record.type === "response" && record.command === "abort"));
});

test("state and messages come from the terminal session", async () => {
  const { pigeond, pi } = await joined();
  pi.idle = false;

  const state = await pigeond.call({ id: "1", type: "get_state" });
  const messages = await pigeond.call({ id: "2", type: "get_messages" });

  assert.deepEqual(state.data, {
    model: { provider: "stand-in", id: "stand-in", api: "anthropic-messages", input: ["text"] },
    thinkingLevel: "medium",
    isStreaming: true,
    isCompacting: false,
    sessionId: "tui",
    sessionFile: "/sessions/tui.jsonl",
    sessionName: "In the terminal",
  });
  assert.deepEqual(messages.data, { messages: [{ role: "user", content: "before" }] });
});

test("commands split across socket writes arrive whole", async () => {
  const { pigeond } = await joined();
  const [first, second, third] = [
    { id: "1", type: "get_state" },
    { id: "2", type: "get_messages" },
    { id: "3", type: "get_state" },
  ].map((command) => JSON.stringify(command));
  const reply = (id: string) => pigeond.next((record) => record.type === "response" && record.id === id);

  pigeond.socket!.write(first + "\n" + second.slice(0, 5));
  const replies = [await reply("1")];
  pigeond.socket!.write(second.slice(5) + "\n" + third.slice(0, 10));
  replies.push(await reply("2"));
  pigeond.socket!.write(third.slice(10) + "\n");
  replies.push(await reply("3"));

  assert.deepEqual(
    replies.map((reply) => reply.command),
    ["get_state", "get_messages", "get_state"],
  );
});

test("a command longer than one socket read arrives whole", async () => {
  const { pigeond, pi } = await joined();
  const message = "x".repeat(1 << 20);

  await pigeond.call({ id: "1", type: "prompt", message });

  assert.equal(pi.sent[0].content, message);
});

test("a command the bridge lacks is refused", async () => {
  const { pigeond } = await joined();

  const reply = await pigeond.call({ id: "1", type: "get_commands" });

  assert.equal(reply.success, false);
  assert.equal(reply.error, "Unknown command: get_commands");
});

test("a dialog the phone answers first closes in the terminal", async () => {
  const { pigeond, pi } = await joined();

  const answer = pi.ctx.ui.select("Pick one", ["a", "b"], { timeout: 5000 });
  const request = await pigeond.next((record) => record.type === "extension_ui_request");
  pigeond.send({ type: "extension_ui_response", id: request.id, value: "b" });

  assert.equal(await answer, "b");
  assert.deepEqual(
    { ...request, id: undefined },
    { type: "extension_ui_request", id: undefined, method: "select", title: "Pick one", options: ["a", "b"], timeout: 5000 },
  );
  assert.equal(pi.dialogs[0].signal.aborted, true);
});

test("a confirm the phone cancels comes back as false", async () => {
  const { pigeond, pi } = await joined();

  const answer = pi.ctx.ui.confirm("Sure?", "There is no undo.");
  const request = await pigeond.next((record) => record.type === "extension_ui_request");
  pigeond.send({ type: "extension_ui_response", id: request.id, cancelled: true });

  assert.equal(await answer, false);
  assert.equal(request.message, "There is no undo.");
});

test("a dialog answered in the terminal closes on the phone", async () => {
  const { pigeond, pi } = await joined();

  const answer = pi.ctx.ui.input("Name", "type here");
  const request = await pigeond.next((record) => record.type === "extension_ui_request");
  pi.dialogs[0].resolve("typed");
  const closed = await pigeond.next((record) => record.type === "extension_ui_closed");

  assert.equal(await answer, "typed");
  assert.equal(closed.id, request.id);
});

test("a dialog asked while pigeond is away stays in the terminal", async () => {
  const pi = new Pi();
  pigeon(pi as any, { PIGEON_SOCKET: join(mkdtempSync(join(tmpdir(), "pigeon-")), "pigeon.sock") });
  pi.emit("session_start", { reason: "startup" });
  pis.push(pi);

  const answer = pi.ctx.ui.input("Name", "type here");
  pi.dialogs[0].resolve("typed");

  assert.equal(await answer, "typed");
  assert.deepEqual(pi.dialogs[0].args, ["Name", "type here"]);
});

test("an editor stays in the terminal, since Pi cannot close it from outside", async () => {
  const { pigeond, pi } = await joined();

  const answer = pi.ctx.ui.editor("Edit", "draft");
  pi.dialogs[0].resolve("edited");

  assert.equal(await answer, "edited");
  assert.ok(!pigeond.records.some((record) => record.type === "extension_ui_request"));
});

test("the bridge retries a second after pigeond goes away and joins again", async (t) => {
  const clock = clocked(t);
  const { pigeond } = await joined();
  await pigeond.stop();
  const restarted = new Pigeond(pigeond.path);
  pigeonds.push(restarted);

  await restarted.listen();
  const waited = await clock.retry();
  const header = await restarted.next((record) => record.type === "session");

  assert.equal(waited, 1000);
  assert.equal(header.id, "tui");
});

test("shutting the session down disconnects and gives the terminal its own dialogs back", async () => {
  const { pigeond, pi } = await joined();

  pi.emit("session_shutdown");
  await new Promise((resolve) => pigeond.socket!.once("close", resolve));
  pis = [];

  assert.equal(pi.ctx.ui.select, pi.originals.select);
});

test("the socket sits in the runtime directory unless PIGEON_SOCKET names one", () => {
  assert.equal(socketPath({ XDG_RUNTIME_DIR: "/run/user/1000" }), "/run/user/1000/pigeon.sock");
  assert.equal(socketPath({ PIGEON_SOCKET: "/tmp/p.sock", XDG_RUNTIME_DIR: "/run/user/1000" }), "/tmp/p.sock");
});

test("without a runtime directory or PIGEON_SOCKET the terminal stays on its own", () => {
  const pi = new Pi();
  pigeon(pi as any, {});
  pi.emit("session_start", { reason: "startup" });

  assert.equal(pi.ctx.ui.select, pi.originals.select);
});

test("a queue still waiting when pigeond restarts is sent again after the header", async (t) => {
  const clock = clocked(t);
  const { pigeond, pi } = await joined();
  pi.idle = false;
  await pigeond.call({ id: "1", type: "follow_up", message: "then this" });
  await pigeond.stop();
  const restarted = new Pigeond(pigeond.path);
  pigeonds.push(restarted);

  await restarted.listen();
  await clock.retry();
  const again = await restarted.next((record) => record.type === "queue_update");

  assert.deepEqual(again.followUp, ["then this"]);
  assert.ok(restarted.records.findIndex((record) => record.type === "session") < restarted.records.indexOf(again));
});

test("a dialog still open when pigeond restarts is asked again", async (t) => {
  const clock = clocked(t);
  const { pigeond, pi } = await joined();
  const answer = pi.ctx.ui.select("Pick one", ["a", "b"]);
  const asked = await pigeond.next((record) => record.type === "extension_ui_request");
  await pigeond.stop();
  const restarted = new Pigeond(pigeond.path);
  pigeonds.push(restarted);

  await restarted.listen();
  await clock.retry();
  const again = await restarted.next((record) => record.type === "extension_ui_request");
  restarted.send({ type: "extension_ui_response", id: again.id, value: "a" });

  assert.equal(again.id, asked.id);
  assert.ok(restarted.records.findIndex((record) => record.type === "session") < restarted.records.indexOf(again));
  assert.equal(await answer, "a");
});

function commanded(mode = "tui", execution = { stdout: "", stderr: "", code: 0 }) {
  const pi = new Pi(mode);
  pi.execution = execution;
  pigeon(pi as any, {});
  return pi;
}

test("/pigeon shows the code that pigeond pair draws until a key is pressed", async () => {
  const pi = commanded("tui", {
    stdout: "▀▄\n▄▀\n\npigeon://pair?address=127.0.0.1%3A8780&name=desktop\n",
    stderr: "",
    code: 0,
  });

  let closed = false;
  const shown = pi.run("pigeon").then(() => (closed = true));
  await new Promise((resolve) => setImmediate(resolve));
  const closedBeforeAKey = closed;
  const lines = pi.screen!.render(80);
  pi.screen!.handleInput("q");
  await shown;

  assert.equal(closedBeforeAKey, false);
  assert.deepEqual(pi.executed, [["pigeond", "pair"]]);
  assert.deepEqual(lines.slice(0, 4), ["▀▄", "▄▀", "", "pigeon://pair?address=127.0.0.1%3A8780&name=desktop"]);
});

test("/pigeon says why pigeond pair failed", async () => {
  const pi = commanded("tui", { stdout: "", stderr: "Error: this machine has no Tailscale IPv4 address\n", code: 1 });

  await pi.run("pigeon");

  assert.deepEqual(pi.notices, [["Error: this machine has no Tailscale IPv4 address", "error"]]);
  assert.equal(pi.screen, undefined);
});

test("/pigeon says pigeond is missing when it cannot be started", async () => {
  const pi = commanded("tui", { stdout: "", stderr: "", code: 1 });

  await pi.run("pigeon");

  assert.deepEqual(pi.notices, [["pigeond is not on pi's PATH", "error"]]);
});

test("/pigeon outside an interactive pi draws nothing", async () => {
  const pi = commanded("rpc");

  await pi.run("pigeon");

  assert.deepEqual(pi.executed, []);
  assert.deepEqual(pi.notices, [["/pigeon shows its code in an interactive pi", "error"]]);
});

const REPLIED = [
  { type: "message", message: { role: "user", content: "Fix the login bug" } },
  { type: "message", message: { role: "assistant", content: [{ type: "text", text: "Fixed it." }] } },
];

function unnamed(env: Json = {}, mode = "rpc") {
  const pi = new Pi(mode);
  pi.sessionName = undefined;
  pi.branch = REPLIED;
  pi.answer = {
    stopReason: "toolUse",
    content: [{ type: "toolCall", name: "name_conversation", arguments: { name: " Login bug fix " } }],
  };
  pigeon(pi as any, env);
  return pi;
}

test("an unnamed session is named after its first reply by the session's own model", async () => {
  const pi = unnamed();

  await pi.emit("agent_settled", { aborted: false });

  assert.equal(pi.sessionName, "Login bug fix");
  const [request] = pi.requests;
  assert.equal(request.model, pi.ctx.model);
  assert.match(request.context.systemPrompt, /Two to five words, in the language the person\nwrote in/);
  assert.deepEqual(request.context.messages[0].content, [
    { type: "text", text: "Person: Fix the login bug\n\nAssistant: Fixed it." },
  ]);
  assert.deepEqual(request.context.tools.map((tool: Json) => tool.name), ["name_conversation"]);
  assert.equal(request.options.toolChoice, "any");
});

test("an OpenAI-family model is forced to the naming tool with required", async () => {
  const pi = unnamed();
  pi.ctx.model = { provider: "ollama", id: "deepseek", api: "openai-completions" };

  await pi.emit("agent_settled", { aborted: false });

  assert.equal(pi.requests[0].options.toolChoice, "required");
});

for (const mode of ["rpc", "tui"]) {
  test(`a ${mode} Pi names its session and offers rename_session`, async () => {
    const pi = unnamed({}, mode);

    await pi.emit("agent_settled", { aborted: false });

    assert.equal(pi.sessionName, "Login bug fix");
    assert.ok(pi.tools.has("rename_session"));
  });

  test(`a ${mode} Pi rolls its automatic compaction through the extension`, async () => {
    const pi = unnamed({}, mode);
    pi.ctx.model.contextWindow = 100_000;
    pi.branch = [
      { type: "message", id: "q1", message: { role: "user", content: "x".repeat(4_000) } },
      ...REPLIED.map((entry, index) => ({ ...entry, id: `e${index}` })),
    ];
    pi.answer = { stopReason: "stop", content: [{ type: "text", text: "Snapshot" }] };
    const event = {
      reason: "threshold",
      branchEntries: pi.branch,
      signal: new AbortController().signal,
      preparation: { tokensBefore: 84_000, settings: { reserveTokens: 16_384 } },
    };

    const results = await Promise.all(pi.handlers.get("session_before_compact")!.map((handler) => handler(event, pi.ctx)));

    assert.equal(results.find(Boolean)?.compaction.firstKeptEntryId, "e0");
  });

  test(`a ${mode} Pi keeps its images under the model's request-size limit through the extension`, async () => {
    const pi = unnamed({}, mode);
    pi.ctx.model = { ...pi.ctx.model, input: ["text", "image"], inputLimits: { maxRequestBytes: 1_000 } };
    const photo = { type: "image", data: "x".repeat(2_000), mimeType: "image/jpeg" };
    const asked = { role: "user", content: [photo] };
    pi.ctx.sessionManager.buildSessionProjection = () => ({ entries: [{ sourceEntry: { id: "q1" }, messages: [asked] }] });
    const handled = async (type: string, event: Json) =>
      (await Promise.all(pi.handlers.get(type)!.map((handler) => handler(event, pi.ctx)))).find(Boolean) as Json;

    const read = await handled("tool_result", { content: [photo] });
    const request = await handled("context_with_system", { messages: [asked] });
    const boundary = await handled("turn_end", { entries: [] });

    assert.equal(read.content.length, 2);
    assert.equal(request.messages[0].content[0].type, "text");
    assert.equal(boundary.entries[0].targetId, "q1");
  });

  test(`a ${mode} Pi is given every session tool`, () => {
    const pi = unnamed({}, mode);

    assert.deepEqual([...pi.tools.keys()].sort(), [
      "answer_question",
      "close_session",
      "list_sessions",
      "peek_session",
      "read_session",
      "rename_session",
      "search_sessions",
      "send_to_session",
      "start_session",
      "stop_session",
      "wait_for_session",
    ]);
  });
}

test("a named session is not named again when it settles", async () => {
  const pi = unnamed();
  pi.sessionName = "Login bug fix";

  await pi.emit("agent_settled", { aborted: false });

  assert.deepEqual(pi.requests, []);
});

test("a name given while the naming call runs is kept", async () => {
  const pi = unnamed();
  const answer = pi.answer;
  pi.ctx.modelRegistry.streamSimple = () => ({
    result: async () => {
      pi.setSessionName("Typed by hand");
      return answer;
    },
  });

  await pi.emit("agent_settled", { aborted: false });

  assert.equal(pi.sessionName, "Typed by hand");
});

test("a session the assistant has not answered yet stays unnamed", async () => {
  const pi = unnamed();
  pi.branch = REPLIED.slice(0, 1);

  await pi.emit("agent_settled", { aborted: false });

  assert.deepEqual(pi.requests, []);
  assert.equal(pi.sessionName, undefined);
});

test("a blank name leaves the session unnamed, and the next settle names it", async () => {
  const pi = unnamed();
  pi.answer.content[0].arguments.name = "  ";

  await pi.emit("agent_settled", { aborted: false });
  const blank = pi.sessionName;
  pi.answer.content[0].arguments.name = "Login bug fix";
  await pi.emit("agent_settled", { aborted: false });

  assert.equal(blank, undefined);
  assert.equal(pi.sessionName, "Login bug fix");
});

test("a failed naming call raises", async () => {
  const pi = unnamed();
  pi.answer = { stopReason: "error", errorMessage: "rate limited", content: [] };

  await assert.rejects(pi.emit("agent_settled", { aborted: false }), /Naming the session failed: rate limited/);
  assert.equal(pi.sessionName, undefined);
});

test("PIGEON_NAMING_MODEL names sessions with the model it points at", async () => {
  const pi = unnamed({ PIGEON_NAMING_MODEL: "openrouter/google/gemini-flash" });
  pi.models = [{ provider: "openrouter", id: "google/gemini-flash", api: "openai-completions" }];

  await pi.emit("agent_settled", { aborted: false });

  assert.equal(pi.requests[0].model, pi.models[0]);
});

test("a PIGEON_NAMING_MODEL pi does not know raises", async () => {
  const pi = unnamed({ PIGEON_NAMING_MODEL: "openrouter/missing" });

  await assert.rejects(pi.emit("agent_settled", { aborted: false }), /PIGEON_NAMING_MODEL openrouter\/missing/);
});

test("the model renames the session with rename_session", async () => {
  const pi = unnamed();

  await pi.tools.get("rename_session")!.execute("call-1", { name: "Deploy pipeline" });

  assert.equal(pi.sessionName, "Deploy pipeline");
});

test("a new session name in the terminal reaches pigeond", async () => {
  const { pigeond, pi } = await joined();

  pi.setSessionName("Login bug fix");
  const changed = await pigeond.next((record) => record.type === "session_info_changed");

  assert.equal(changed.name, "Login bug fix");
});
