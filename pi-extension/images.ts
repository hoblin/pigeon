import type { ExtensionContext } from "@earendil-works/pi-coding-agent";

type Json = { [key: string]: any };

const DESCRIBE =
  "Describe what you found in this image before you read the next one. Older images leave the context; your description is what stays.";

export function askToDescribeImages(event: Json, ctx: ExtensionContext) {
  if (!budget(ctx) || !event.content.some(isImage)) return;
  return { content: [...event.content, { type: "text", text: DESCRIBE }], structuredContent: event.structuredContent };
}

export function cutOldestImages(event: Json, ctx: ExtensionContext) {
  const limit = budget(ctx);
  if (!limit) return;
  const { contextEntries, llmMessages, pendingMessages } = event.context;
  const size = Buffer.byteLength(JSON.stringify([...llmMessages, ...pendingMessages]));
  if (size <= limit) return;
  const share = Math.max(limit / 2, size - limit);
  const paths = readPaths(contextEntries);
  const edits: Json[] = [];
  let removed = 0;
  for (const { sourceEntry, messages } of contextEntries) {
    if (removed >= share) break;
    const content = messages[0]?.content;
    if (!Array.isArray(content) || !content.some(isImage)) continue;
    const path = paths.get(messages[0].toolCallId);
    const placeholder = { type: "text", text: path ? `[Image out of context: ${path}]` : "[Image out of context]" };
    edits.push({
      type: "context_edit",
      targetId: sourceEntry.id,
      replacement: { content: content.map((block: Json) => (isImage(block) ? placeholder : block)) },
    });
    removed += content.filter(isImage).reduce((total: number, image: Json) => total + image.data.length, 0);
  }
  return { entries: [...event.entries, ...edits] };
}

function budget({ model }: ExtensionContext): number | undefined {
  return model?.input.includes("image") ? model.inputLimits?.maxRequestBytes : undefined;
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
