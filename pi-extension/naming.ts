import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

type Json = { [key: string]: any };

const BUDGET_CHARACTERS = 16_000;
const PROMPT = `You name a conversation between a person and an assistant, from the newest part of it.
Answer with the name alone, through the tool you are given.

The name says what the conversation is about right now: the subject of the latest
exchange, not the history behind it. Two to five words, in the language the person
wrote in, written the way a title is written in that language. No quotes, no trailing
period, no "Conversation about". Where the transcript names a thing — a project,
a file, a bug, a feature — prefer it over a generic phrase.`;
const PARAMETERS = {
  type: "object",
  properties: {
    name: {
      type: "string",
      description:
        "Two to five words saying what the conversation is about now, in the language the person wrote in; no quotes, no trailing period",
    },
  },
  required: ["name"],
};
const NAMING_TOOL = { name: "name_conversation", description: "Name the conversation.", parameters: PARAMETERS };

export function text(content: string | Json[]): string {
  if (typeof content === "string") return content;
  return content
    .filter((block) => block.type === "text")
    .map((block) => block.text)
    .join("");
}

export function transcript(entries: Json[]): string | undefined {
  const kept: string[] = [];
  let spent = 0;
  for (const line of lines(entries).reverse()) {
    spent += line.length;
    if (spent > BUDGET_CHARACTERS && kept.length) break;
    kept.unshift(line);
  }
  if (!kept.some((line) => line.startsWith("Assistant: "))) return undefined;
  return kept.join("\n\n");
}

export function lines(entries: Json[]): string[] {
  const written: string[] = [];
  let calls = 0;
  const flush = () => {
    if (calls) written.push(`[${calls} tool ${calls === 1 ? "call" : "calls"}]`);
    calls = 0;
  };
  for (const { type, message } of entries) {
    if (type !== "message") continue;
    if (message.role === "user") {
      flush();
      written.push(`Person: ${text(message.content)}`);
    }
    if (message.role === "assistant") {
      const said = text(message.content);
      if (said) {
        flush();
        written.push(`Assistant: ${said}`);
      }
      calls += message.content.filter((block: Json) => block.type === "toolCall").length;
    }
  }
  flush();
  return written;
}

export async function nameSession(pi: ExtensionAPI, ctx: ExtensionContext, env: NodeJS.ProcessEnv) {
  if (pi.getSessionName()) return;
  const conversation = transcript(ctx.sessionManager.getBranch());
  if (!conversation) return;
  const model = namingModel(ctx, env);
  const answer = await ctx.modelRegistry
    .streamSimple(
      model,
      {
        systemPrompt: PROMPT,
        messages: [{ role: "user", content: [{ type: "text", text: conversation }], timestamp: Date.now() }],
        tools: [NAMING_TOOL],
      },
      { toolChoice: model.api.includes("openai") ? "required" : "any" },
    )
    .result();
  if (answer.stopReason === "error") throw new Error(`Naming the session failed: ${answer.errorMessage}`);
  const named = answer.content.find((block: Json) => block.type === "toolCall")?.arguments.name?.trim();
  if (named && !pi.getSessionName()) pi.setSessionName(named);
}

function namingModel(ctx: ExtensionContext, env: NodeJS.ProcessEnv) {
  const configured = env.PIGEON_NAMING_MODEL;
  if (!configured) return ctx.model!;
  const slash = configured.indexOf("/");
  const model = ctx.modelRegistry.find(configured.slice(0, slash), configured.slice(slash + 1));
  if (!model) throw new Error(`PIGEON_NAMING_MODEL ${configured} is not a model pi knows`);
  return model;
}

export function renameTool(pi: ExtensionAPI) {
  return {
    name: "rename_session",
    label: "Rename session",
    description:
      "Rename this conversation to what is being discussed now. Call it when the subject has moved on from the name the conversation has.",
    parameters: PARAMETERS,
    async execute(_toolCallId: string, params: { name: string }) {
      pi.setSessionName(params.name);
      return { content: [{ type: "text", text: "OK." }], details: undefined };
    },
  };
}
