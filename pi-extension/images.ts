import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

type Json = { [key: string]: any };

const DESCRIBE =
  "Describe what you found in this image before you read the next one. Older images leave the context; your description is what stays.";

export function keepImagesUnderLimit(pi: ExtensionAPI) {
  let unsaved: Json[] = [];
  pi.on("tool_result", (event: Json, ctx) => {
    if (!budget(ctx) || !event.content.some(isImage)) return;
    return { content: [...event.content, { type: "text", text: DESCRIBE }], structuredContent: event.structuredContent };
  });
  pi.on("context_with_system", (event: Json, ctx) => {
    const limit = budget(ctx);
    if (!limit) return;
    const size = Buffer.byteLength(JSON.stringify(event.messages));
    if (size <= limit) return;
    const { edits, placeholders } = cutOldest(ctx.sessionManager.buildSessionProjection().entries, Math.max(limit / 2, size - limit));
    unsaved.push(...edits);
    return { messages: event.messages.map((message: Json) => withPlaceholders(message, placeholders)) };
  });
  pi.on("turn_end", (event: Json) => {
    if (!unsaved.length) return;
    const entries = [...event.entries, ...unsaved];
    unsaved = [];
    return { entries };
  });
}

function budget({ model }: ExtensionContext): number | undefined {
  return model?.input.includes("image") ? model.inputLimits?.maxRequestBytes : undefined;
}

function cutOldest(entries: Json[], share: number) {
  const paths = readPaths(entries);
  const edits: Json[] = [];
  const placeholders = new Map<string, Json>();
  let removed = 0;
  for (const { sourceEntry, messages } of entries) {
    if (removed >= share) break;
    const content = messages[0]?.content;
    if (!Array.isArray(content) || !content.some(isImage)) continue;
    const path = paths.get(messages[0].toolCallId);
    const placeholder = { type: "text", text: path ? `[Image out of context: ${path}]` : "[Image out of context]" };
    for (const image of content.filter(isImage)) {
      placeholders.set(image.data, placeholder);
      removed += image.data.length;
    }
    edits.push({ type: "context_edit", targetId: sourceEntry.id, replacement: { content: withPlaceholders({ content }, placeholders).content } });
  }
  return { edits, placeholders };
}

function withPlaceholders(message: Json, placeholders: Map<string, Json>): Json {
  if (!Array.isArray(message.content) || !message.content.some((block: Json) => placeholders.has(block.data))) return message;
  return { ...message, content: message.content.map((block: Json) => (isImage(block) && placeholders.get(block.data)) || block) };
}

function readPaths(entries: Json[]): Map<string, string> {
  const calls = entries.flatMap(({ messages }) => messages.filter((message: Json) => message.role === "assistant"));
  return new Map(
    calls
      .flatMap((message: Json) => message.content)
      .filter((block: Json) => block.type === "toolCall" && block.name === "read")
      .map((call: Json) => [call.id, call.arguments.path]),
  );
}

const isImage = (block: Json) => block.type === "image";
