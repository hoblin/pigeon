import { connect } from "node:net";
import type { ExtensionContext } from "@earendil-works/pi-coding-agent";

type Json = { [key: string]: any };

export function ask(path: string | undefined, request: Json): Promise<string> {
  if (!path) return Promise.reject(new Error("pigeond is out of reach: neither PIGEON_SOCKET nor XDG_RUNTIME_DIR is set"));
  return new Promise((resolve, reject) => {
    let reply = "";
    const socket = connect(path, () => socket.write(JSON.stringify(request) + "\n"));
    socket.setEncoding("utf8");
    socket.on("data", (chunk: string) => (reply += chunk));
    socket.on("error", (error) => reject(new Error(`pigeond at ${path}: ${error.message}`)));
    socket.on("close", () => {
      try {
        const { text, error } = JSON.parse(reply);
        error ? reject(new Error(error)) : resolve(text);
      } catch {
        reject(new Error(`pigeond at ${path} closed without an answer`));
      }
    });
  });
}

export const said = (text: string) => ({ content: [{ type: "text", text }], details: undefined });

export function recallTools(path: string | undefined) {
  return [
    {
      name: "search_sessions",
      label: "Search sessions",
      description:
        "What the person and you said in earlier sessions, in every project, best match first, as snippets. " +
        "Reach for it when the person refers to something from before: a decision, a fix, a discussion. " +
        "This session is left out. Any keyword matches, also inside a longer word, so a stem finds its " +
        "inflected forms. read_session reads the conversation around a hit.",
      parameters: { type: "object", properties: { keywords: { type: "string" } }, required: ["keywords"] },
      async execute(_toolCallId: string, params: { keywords: string }, _signal: unknown, _onUpdate: unknown, ctx: ExtensionContext) {
        return said(await ask(path, { type: "search", keywords: params.keywords, except: ctx.sessionManager.getSessionId() }));
      },
    },
    {
      name: "read_session",
      label: "Read session",
      description:
        "An earlier session around one line, as the conversation it was: what the person and you said, " +
        "without tool calls and their results. Its session_id and line come from search_sessions.",
      parameters: {
        type: "object",
        properties: { session_id: { type: "string" }, line: { type: "integer" } },
        required: ["session_id", "line"],
      },
      async execute(_toolCallId: string, params: { session_id: string; line: number }) {
        return said(await ask(path, { type: "read", session_id: params.session_id, line: params.line }));
      },
    },
  ];
}
