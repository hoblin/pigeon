import type { ExtensionContext } from "@earendil-works/pi-coding-agent";

import { ask, said } from "./recall.ts";

type Properties = { [name: string]: { type: string; description?: string } };

type Peer = {
  name: string;
  label: string;
  request: string;
  description: string;
  properties?: Properties;
  required?: string[];
};

const sessionName = { session_name: { type: "string" } };

export function peerTools(path: string | undefined) {
  const tool = ({ name, label, request, description, properties = {}, required = [] }: Peer) => ({
    name,
    label,
    description,
    parameters: { type: "object", properties, required },
    async execute(_toolCallId: string, params: object, _signal: unknown, _onUpdate: unknown, ctx: ExtensionContext) {
      return said(await ask(path, { ...params, type: request, from: ctx.sessionManager.getSessionId() }));
    },
  });

  return [
    tool({
      name: "list_sessions",
      label: "List sessions",
      request: "list",
      description:
        "Who is busy with what: the sessions on this computer, archived ones aside. Each entry opens with its " +
        "name, the address the session tools take.",
    }),
    tool({
      name: "send_to_session",
      label: "Send to session",
      request: "send",
      description:
        "Ask or tell another session something. An idle session starts on it at once, a busy one reads it when " +
        "it finishes, a sleeping one is woken for it. It arrives marked with your session's name, and that session " +
        "writes back as a message of its own if it has something to say; when you need to know it is done, " +
        "wait_for_session tells you. A message starting with / arrives unmarked, so a skill, prompt or extension " +
        "command runs; Pi's built-in commands don't, and stop_session and close_session stand in for Esc and /exit. " +
        "A session sees nothing of another's conversation: say everything it needs, and answer a message from a " +
        "session through this tool when you have something to add.",
      properties: { ...sessionName, message: { type: "string" } },
      required: ["session_name", "message"],
    }),
    tool({
      name: "start_session",
      label: "Start session",
      request: "start",
      description:
        "Open a new session in a directory to hand it work, and learn its name. The first message sets it to " +
        "work, marked as from you, or as typed when it starts with /; without one it waits for send_to_session.",
      properties: {
        cwd: { type: "string", description: "Absolute, under ~, or relative to your own directory." },
        message: { type: "string" },
        model: { type: "string", description: "provider/id. Pi's default otherwise." },
      },
      required: ["cwd"],
    }),
    tool({
      name: "stop_session",
      label: "Stop session",
      request: "stop",
      description:
        "Stop what a session is doing, as Esc does: its run ends and a question it asks is cancelled. It stays " +
        "open for the next message.",
      properties: sessionName,
      required: ["session_name"],
    }),
    tool({
      name: "close_session",
      label: "Close session",
      request: "close",
      description:
        "Retire a session whose work is done. It must be idle, and one in a terminal closes only there. It keeps " +
        "its name, and any message wakes it, so send one only with new work.",
      properties: sessionName,
      required: ["session_name"],
    }),
    tool({
      name: "peek_session",
      label: "Peek at session",
      request: "peek",
      description:
        "See what a session is doing without waking it: its state, the question it asks, and its latest steps, " +
        "shortened. For whether it is stuck or on track.",
      properties: sessionName,
      required: ["session_name"],
    }),
    tool({
      name: "wait_for_session",
      label: "Wait for session",
      request: "wait",
      description:
        "Be told once when a session goes idle, asks the person a question or is closed. If it already has, the " +
        "answer says so now; otherwise the news comes later as a message that wakes you, so end your turn instead " +
        "of checking. A pigeond restart drops the waits not yet told: list_sessions shows where things stand after one.",
      properties: sessionName,
      required: ["session_name"],
    }),
    tool({
      name: "answer_question",
      label: "Answer question",
      request: "answer",
      description:
        "Answer, in the person's place, the question a session is asking them. The question, as list_sessions or " +
        "peek_session shows it, says what it takes: one of its options, yes or no, or text.",
      properties: {
        ...sessionName,
        answer: { type: "string" },
        cancel: { type: "boolean", description: "Dismiss it unanswered." },
      },
      required: ["session_name"],
    }),
  ];
}
