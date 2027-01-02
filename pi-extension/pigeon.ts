import { randomUUID } from "node:crypto";
import { connect, type Socket } from "node:net";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

import { compact } from "./compaction.ts";
import { askToDescribeImages, cutOldestImages } from "./images.ts";
import { nameSession, renameTool, text } from "./naming.ts";
import { peerTools } from "./peers.ts";
import { recallTools } from "./recall.ts";

type Json = { [key: string]: any };
type Dialog = "select" | "confirm" | "input";
type Queue = "steering" | "followUp";

const RETRY_MS = 1000;
const FORWARDED = [
  "agent_start",
  "agent_end",
  "agent_settled",
  "turn_start",
  "message_start",
  "message_update",
  "message_end",
  "tool_execution_start",
  "tool_execution_update",
  "tool_execution_end",
  "session_info_changed",
] as const;
const DIALOG_FIELD: { [method in Dialog]: string } = {
  select: "options",
  confirm: "message",
  input: "placeholder",
};

export function socketPath(env = process.env): string | undefined {
  return env.PIGEON_SOCKET ?? (env.XDG_RUNTIME_DIR && join(env.XDG_RUNTIME_DIR, "pigeon.sock"));
}

export default function pigeon(pi: ExtensionAPI, env = process.env) {
  const path = socketPath(env);
  let bridge: Bridge | undefined;
  pi.registerCommand("pigeon", {
    description: "Show the QR code that pairs the Pigeon app with this computer",
    handler: async (_args, ctx) => {
      if (ctx.mode !== "tui") return ctx.ui.notify("/pigeon shows its code in an interactive pi", "error");
      const { stdout, stderr, code } = await pi.exec("pigeond", ["pair"]);
      if (code !== 0) return ctx.ui.notify(stderr.trim() || "pigeond is not on pi's PATH", "error");
      await ctx.ui.custom<void>((_tui, _theme, _keybindings, done) => ({
        render: (width: number) => [...stdout.trimEnd().split("\n"), "", "Press any key to close."].map((line) => line.slice(0, width)),
        handleInput: () => done(),
        invalidate: () => {},
      }));
    },
  });
  pi.on("session_start", (_event, ctx) => {
    if (ctx.mode === "tui" && path) bridge = new Bridge(pi, ctx, path);
  });
  pi.on("session_shutdown", () => {
    bridge?.close();
    bridge = undefined;
  });
  for (const type of FORWARDED) {
    pi.on(type, (event: Json) => bridge?.send(type === "message_update" ? delta(event) : event));
  }
  pi.on("message_start", (event: Json) => bridge?.consumed(event.message));
  pi.on("agent_settled", () => bridge?.settled());
  pi.on("agent_settled", (_event, ctx) => nameSession(pi, ctx, env));
  pi.registerTool(renameTool(pi));
  for (const tool of [...recallTools(path), ...peerTools(path)]) pi.registerTool(tool);
  pi.on("session_before_compact", () => bridge?.compaction(true, { type: "compaction_start" }));
  pi.on("session_before_compact", (event: Json, ctx) => compact(event, ctx));
  pi.on("tool_result", (event: Json, ctx) => askToDescribeImages(event, ctx));
  pi.on("turn_end", (event: Json, ctx) => cutOldestImages(event, ctx));
  pi.on("session_compact", () => bridge?.compaction(false, { type: "compaction_end" }));
  pi.on("session_compact_failed", (event: Json) =>
    bridge?.compaction(false, { type: "compaction_end", errorMessage: event.errorMessage }),
  );
}

function delta({ message, assistantMessageEvent, ...event }: Json): Json {
  const { partial, ...update } = assistantMessageEvent;
  if (update.type === "toolcall_start") {
    const call = partial.content[update.contentIndex];
    Object.assign(update, { id: call.id, toolName: call.name });
  }
  return { ...event, usage: message.usage, assistantMessageEvent: update };
}

class Bridge {
  private socket?: Socket;
  private timer?: NodeJS.Timeout;
  private closed = false;
  private compacting = false;
  private answers = new Map<string, (answer: Json) => void>();
  private asked = new Map<string, Json>();
  private idle: (() => void)[] = [];
  private queue: { [kind in Queue]: string[] } = { steering: [], followUp: [] };
  private restore: () => void;
  private pi: ExtensionAPI;
  private ctx: ExtensionContext;
  private path: string;

  constructor(pi: ExtensionAPI, ctx: ExtensionContext, path: string) {
    this.pi = pi;
    this.ctx = ctx;
    this.path = path;
    this.restore = this.mirror(ctx.ui as Json);
    this.connect();
  }

  send(record: Json) {
    this.socket?.write(JSON.stringify(record) + "\n");
  }

  settled() {
    this.idle.splice(0).forEach((wake) => wake());
    if (!this.queued()) return;
    this.queue = { steering: [], followUp: [] };
    this.send({ type: "queue_update", ...this.queue });
  }

  private queued(): boolean {
    return this.queue.steering.length + this.queue.followUp.length > 0;
  }

  consumed(message: Json) {
    if (message.role !== "user") return;
    const said = text(message.content);
    const kind = (["steering", "followUp"] as const).find((kind) => this.queue[kind].includes(said));
    if (!kind) return;
    this.queue[kind].splice(this.queue[kind].indexOf(said), 1);
    this.send({ type: "queue_update", ...this.queue });
  }

  compaction(running: boolean, record: Json) {
    this.compacting = running;
    this.send(record);
  }

  close() {
    this.closed = true;
    clearTimeout(this.timer);
    this.restore();
    this.socket?.end();
  }

  private connect() {
    const socket = connect(this.path);
    let pending: string[] = [];
    socket.setEncoding("utf8");
    socket.on("connect", () => {
      if (this.closed) return socket.end();
      this.socket = socket;
      this.send({
        type: "session",
        id: this.ctx.sessionManager.getSessionId(),
        cwd: this.ctx.cwd,
        name: this.pi.getSessionName(),
      });
      this.asked.forEach((request) => this.send(request));
      if (this.queued()) this.send({ type: "queue_update", ...this.queue });
    });
    socket.on("data", (chunk: string) => {
      const parts = chunk.split("\n");
      if (parts.length === 1) return pending.push(chunk);
      const lines = [pending.join("") + parts[0], ...parts.slice(1, -1)];
      pending = [parts.at(-1)!];
      for (const line of lines) if (line.trim()) this.handle(JSON.parse(line));
    });
    socket.on("error", () => {});
    socket.on("close", () => {
      if (this.socket === socket) this.socket = undefined;
      if (!this.closed) this.timer = setTimeout(() => this.connect(), RETRY_MS);
    });
  }

  private async handle(command: Json) {
    if (command.type === "extension_ui_response") {
      this.answers.get(command.id)?.(command);
      return;
    }
    const socket = this.socket;
    const reply: Json = { type: "response", command: command.type, id: command.id };
    try {
      const data = await this.run(command);
      Object.assign(reply, { success: true }, data === undefined ? {} : { data });
    } catch (error) {
      Object.assign(reply, { success: false, error: (error as Error).message });
    }
    if (this.socket === socket) this.send(reply);
  }

  private async run(command: Json): Promise<Json | undefined> {
    switch (command.type) {
      case "prompt":
        return this.deliver(command, command.streamingBehavior);
      case "steer":
        return this.deliver(command, "steer");
      case "follow_up":
        return this.deliver(command, "followUp");
      case "abort":
        return this.abort();
      case "get_state":
        return {
          model: this.ctx.model,
          thinkingLevel: this.pi.getThinkingLevel(),
          isStreaming: this.running(),
          isCompacting: this.compacting,
          sessionId: this.ctx.sessionManager.getSessionId(),
          sessionFile: this.ctx.sessionManager.getSessionFile(),
          sessionName: this.pi.getSessionName(),
        };
      case "get_messages":
        return { messages: this.ctx.sessionManager.buildSessionContext().messages };
      default:
        throw new Error(`Unknown command: ${command.type}`);
    }
  }

  private running(): boolean {
    return !this.ctx.isIdle() && !this.compacting;
  }

  private async abort(): Promise<undefined> {
    const settled = this.running() ? new Promise<void>((wake) => this.idle.push(wake)) : undefined;
    this.ctx.abort();
    await settled;
    return undefined;
  }

  private deliver(command: Json, deliverAs?: "steer" | "followUp"): Json {
    const content = command.images?.length
      ? [{ type: "text", text: command.message }, ...command.images]
      : command.message;
    if (this.ctx.isIdle()) {
      this.pi.sendUserMessage(content, { expandPromptTemplates: true });
      return { disposition: "started" };
    }
    if (!deliverAs) throw new Error("Agent is already processing");
    this.pi.sendUserMessage(content, { deliverAs, expandPromptTemplates: true });
    this.queue[deliverAs === "steer" ? "steering" : "followUp"].push(command.message);
    this.send({ type: "queue_update", ...this.queue });
    return { disposition: "queued" };
  }

  private mirror(ui: Json): () => void {
    const methods = Object.keys(DIALOG_FIELD) as Dialog[];
    const originals = Object.fromEntries(methods.map((method) => [method, ui[method]]));
    for (const method of methods) {
      ui[method] = (title: string, detail: unknown, options?: Json) =>
        this.ask(method, { title, [DIALOG_FIELD[method]]: detail, timeout: options?.timeout }, (signal) =>
          originals[method].call(ui, title, detail, {
            ...options,
            signal: options?.signal ? AbortSignal.any([options.signal, signal]) : signal,
          }),
        );
    }
    return () => Object.assign(ui, originals);
  }

  private async ask(method: Dialog, request: Json, local: (signal: AbortSignal) => Promise<unknown>) {
    const dismiss = new AbortController();
    if (!this.socket) return local(dismiss.signal);
    const id = randomUUID();
    const phone = new Promise<Json>((resolve) => this.answers.set(id, resolve));
    this.asked.set(id, { type: "extension_ui_request", id, method, ...request });
    this.send(this.asked.get(id)!);
    const terminal = local(dismiss.signal);
    const first = await Promise.race([
      terminal.then((value) => ({ value })),
      phone.then((answer) => ({ answer })),
    ]);
    this.answers.delete(id);
    this.asked.delete(id);
    if ("value" in first) {
      this.send({ type: "extension_ui_closed", id });
      return first.value;
    }
    dismiss.abort();
    const { answer } = first;
    if (method === "confirm") return answer.confirmed === true;
    return answer.cancelled ? undefined : answer.value;
  }
}
