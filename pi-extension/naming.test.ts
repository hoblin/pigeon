import assert from "node:assert/strict";
import { test } from "node:test";

import { transcript } from "./naming.ts";

const person = (content: unknown) => ({ type: "message", message: { role: "user", content } });
const assistant = (...content: unknown[]) => ({ type: "message", message: { role: "assistant", content } });
const said = (text: string) => ({ type: "text", text });
const call = { type: "toolCall", id: "call", name: "bash", arguments: {} };
const result = { type: "message", message: { role: "toolResult", content: [said("output")] } };

test("a transcript keeps what the person and the assistant said and collapses tool calls", () => {
  const entries = [
    person([said("Look this up")]),
    assistant(said("Let me check."), call),
    result,
    assistant(call),
    result,
    assistant(said("Here it is.")),
    person("Thanks"),
    assistant(call),
    result,
    assistant(said("Done.")),
  ];

  assert.equal(
    transcript(entries),
    "Person: Look this up\n\nAssistant: Let me check.\n\n[2 tool calls]\n\nAssistant: Here it is.\n\nPerson: Thanks\n\n[1 tool call]\n\nAssistant: Done.",
  );
});

test("a transcript walks back from the newest turn until the budget runs out", () => {
  const entries = [person("x".repeat(15_990)), person("Rename the app"), assistant(said("Renamed."))];

  assert.equal(transcript(entries), "Person: Rename the app\n\nAssistant: Renamed.");
});

test("a transcript keeps the newest turn even when it alone is over the budget", () => {
  const long = "y".repeat(20_000);

  assert.equal(transcript([person("Hi"), assistant(said(long))]), `Assistant: ${long}`);
});

test("there is no transcript before the assistant has said anything", () => {
  assert.equal(transcript([person("Hi"), assistant(call), result]), undefined);
});
