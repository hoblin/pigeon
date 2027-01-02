import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

type Json = { [key: string]: any };

const DESCRIBE =
  "Describe what you found in this image before you read the next one. Older images leave the context; your description is what stays.";

export function keepImagesUnderLimit(pi: ExtensionAPI) {
  let unsaved: Json[] = [];
  pi.on("tool_result", (event: Json, ctx) => {
    if (!requestLimit(ctx) || !event.content.some(isImage)) return;
    return { content: [...event.content, { type: "text", text: DESCRIBE }], structuredContent: event.structuredContent };
  });
  pi.on("context_with_system", (event: Json, ctx) => {
    unsaved = [];
    const limit = requestLimit(ctx);
    if (!limit) return;
    const size = Buffer.byteLength(JSON.stringify(event.messages));
    if (size <= limit) return;
    const edits = cutOldest(ctx.sessionManager.buildSessionProjection().entries, Math.max(limit / 2, size - limit));
    unsaved = edits.map(({ edit }) => edit);
    const cut = new Map(edits.map(({ key, edit }) => [key, edit.replacement.content]));
    return { messages: event.messages.map((message: Json) => (cut.has(messageKey(message)) ? { ...message, content: cut.get(messageKey(message)) } : message)) };
  });
  pi.on("turn_end", (event: Json) => {
    if (!unsaved.length) return;
    const entries = [...event.entries, ...unsaved];
    unsaved = [];
    return { entries };
  });
}

function requestLimit({ model }: ExtensionContext): number | undefined {
  return model?.input.includes("image") ? model.inputLimits?.maxRequestBytes : undefined;
}

function cutOldest(entries: Json[], bytesToCut: number) {
  const paths = pathsByCall(entries);
  const edits: { key: string; edit: Json }[] = [];
  let removed = 0;
  for (const { sourceEntry, messages: [message] } of entries) {
    if (removed >= bytesToCut) break;
    if (!Array.isArray(message?.content) || !message.content.some(isImage)) continue;
    const path = paths.get(message.toolCallId);
    const placeholder = { type: "text", text: path ? `[Image out of context: ${path}]` : "[Image out of context]" };
    const content = message.content.map((block: Json) => (isImage(block) ? placeholder : block));
    edits.push({ key: messageKey(message), edit: { type: "context_edit", targetId: sourceEntry.id, replacement: { content } } });
    removed += message.content.filter(isImage).reduce((total: number, image: Json) => total + image.data.length, 0);
  }
  return edits;
}

const messageKey = (message: Json) => `${message.role} ${message.timestamp} ${message.toolCallId ?? ""}`;

function pathsByCall(entries: Json[]): Map<string, string> {
  const calls = entries.flatMap(({ messages }) => messages.filter((message: Json) => message.role === "assistant"));
  return new Map(
    calls
      .flatMap((message: Json) => message.content)
      .filter((block: Json) => block.type === "toolCall" && block.name === "read")
      .map((call: Json) => [call.id, call.arguments.path]),
  );
}

const isImage = (block: Json) => block.type === "image";
