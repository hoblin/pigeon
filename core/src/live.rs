use serde_json::{Map, Value, json};

use crate::protocol::object;

#[derive(Default)]
pub struct Live {
    seq: u64,
    pub working: bool,
    pub working_since: Option<jiff::Timestamp>,
    pub dialogs: Vec<Value>,
    draft: Option<Value>,
    pub running: Vec<Value>,
    steering: Vec<Value>,
    follow_up: Vec<Value>,
}

impl Live {
    pub fn record(&mut self, record: &Value) -> u64 {
        let assistant = record["message"]["role"] == "assistant";
        match record["type"].as_str().unwrap_or_default() {
            "agent_start" if !self.working => {
                self.working = true;
                self.working_since = Some(jiff::Timestamp::now());
            }
            "agent_settled" => self.working = false,
            "message_start" if assistant => self.draft = Some(record["message"].clone()),
            "message_end" if assistant => self.draft = None,
            "message_update" => {
                if let Some(draft) = &mut self.draft {
                    grow(draft, &record["assistantMessageEvent"]);
                }
            }
            "tool_execution_start" => self.running.push(record.clone()),
            "tool_execution_update" => {
                if let Some(tool) = self
                    .running
                    .iter_mut()
                    .find(|tool| tool["toolCallId"] == record["toolCallId"])
                {
                    *tool = record.clone();
                }
            }
            "tool_execution_end" => self
                .running
                .retain(|tool| tool["toolCallId"] != record["toolCallId"]),
            "queue_update" => {
                self.steering = list(&record["steering"]);
                self.follow_up = list(&record["followUp"]);
            }
            _ => {}
        }
        self.seq += 1;
        self.seq
    }

    pub fn snapshot(&self) -> Map<String, Value> {
        object(json!({
            "seq": self.seq,
            "dialogs": self.dialogs,
            "draft": self.draft,
            "running": self.running,
            "steering": self.steering,
            "followUp": self.follow_up,
        }))
    }
}

fn list(value: &Value) -> Vec<Value> {
    value.as_array().cloned().unwrap_or_default()
}

fn grow(draft: &mut Value, update: &Value) {
    let Some(content) = draft["content"].as_array_mut() else {
        return;
    };
    let Some((kind, step)) = update["type"]
        .as_str()
        .and_then(|kind| kind.split_once('_'))
    else {
        return;
    };
    let index = update["contentIndex"].as_u64().unwrap_or_default() as usize;
    if content.len() <= index {
        content.resize(index + 1, Value::Null);
    }
    let block = &mut content[index];
    match (kind, step) {
        ("toolcall", "start") => {
            *block = json!({"type": "toolCall", "id": update["id"], "name": update["toolName"], "arguments": {}});
        }
        ("toolcall", "end") => *block = update["toolCall"].clone(),
        ("text" | "thinking", "delta") => {
            if let (Value::String(text), Some(delta)) =
                (field(block, kind), update["delta"].as_str())
            {
                text.push_str(delta);
            }
        }
        ("text" | "thinking", "start") => *block = json!({"type": kind, kind: ""}),
        ("text" | "thinking", "end") => *field(block, kind) = update["content"].clone(),
        _ => {}
    }
}

fn field<'a>(block: &'a mut Value, kind: &str) -> &'a mut Value {
    if block["type"] != kind {
        *block = json!({"type": kind, kind: ""});
    }
    &mut block[kind]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(updates: &[Value]) -> Value {
        let mut live = Live::default();
        live.record(&json!({"type": "message_start", "message": {"role": "assistant", "content": [], "stopReason": "pending"}}));
        for update in updates {
            live.record(&json!({"type": "message_update", "assistantMessageEvent": update}));
        }
        live.snapshot()["draft"].clone()
    }

    #[test]
    fn a_draft_grows_its_text_and_thinking_from_deltas() {
        let draft = draft(&[
            json!({"type": "thinking_start", "contentIndex": 0}),
            json!({"type": "thinking_delta", "contentIndex": 0, "delta": "Let me "}),
            json!({"type": "thinking_delta", "contentIndex": 0, "delta": "see"}),
            json!({"type": "text_delta", "contentIndex": 1, "delta": "It "}),
            json!({"type": "text_delta", "contentIndex": 1, "delta": "works"}),
        ]);

        assert_eq!(
            draft["content"],
            json!([{"type": "thinking", "thinking": "Let me see"}, {"type": "text", "text": "It works"}])
        );
        assert_eq!(draft["stopReason"], "pending");
    }

    #[test]
    fn a_block_starts_over_from_its_start_although_the_message_start_already_held_its_first_delta()
    {
        let mut live = Live::default();
        live.record(&json!({"type": "message_start", "message": {"role": "assistant", "content": [{"type": "thinking", "thinking": "The"}]}}));
        for update in [
            json!({"type": "thinking_start", "contentIndex": 0}),
            json!({"type": "thinking_delta", "contentIndex": 0, "delta": "The"}),
            json!({"type": "thinking_delta", "contentIndex": 0, "delta": " user"}),
        ] {
            live.record(&json!({"type": "message_update", "assistantMessageEvent": update}));
        }

        assert_eq!(
            live.snapshot()["draft"]["content"],
            json!([{"type": "thinking", "thinking": "The user"}])
        );
    }

    #[test]
    fn the_end_of_a_block_replaces_what_its_deltas_built() {
        let draft = draft(&[
            json!({"type": "text_start", "contentIndex": 0}),
            json!({"type": "text_delta", "contentIndex": 0, "delta": "draf"}),
            json!({"type": "text_end", "contentIndex": 0, "content": "drafted"}),
        ]);

        assert_eq!(
            draft["content"],
            json!([{"type": "text", "text": "drafted"}])
        );
    }

    #[test]
    fn a_tool_call_in_a_draft_takes_its_final_arguments_at_its_end() {
        let started = draft(&[
            json!({"type": "toolcall_start", "contentIndex": 0, "id": "call-1", "toolName": "bash"}),
        ]);
        let ended = draft(&[
            json!({"type": "toolcall_start", "contentIndex": 0, "id": "call-1", "toolName": "bash"}),
            json!({"type": "toolcall_delta", "contentIndex": 0, "delta": "{\"command\""}),
            json!({"type": "toolcall_end", "contentIndex": 0, "toolCall": {"type": "toolCall", "id": "call-1", "name": "bash", "arguments": {"command": "ls"}}}),
        ]);

        assert_eq!(
            started["content"],
            json!([{"type": "toolCall", "id": "call-1", "name": "bash", "arguments": {}}])
        );
        assert_eq!(ended["content"][0]["arguments"], json!({"command": "ls"}));
    }

    #[test]
    fn a_draft_ends_with_its_assistant_message_but_not_with_a_user_message() {
        let mut live = Live::default();
        live.record(
            &json!({"type": "message_start", "message": {"role": "assistant", "content": []}}),
        );
        live.record(&json!({"type": "message_end", "message": {"role": "user", "content": []}}));
        let drafting = live.snapshot()["draft"].clone();
        live.record(
            &json!({"type": "message_end", "message": {"role": "assistant", "content": []}}),
        );

        assert_eq!(drafting["role"], "assistant");
        assert_eq!(live.snapshot()["draft"], Value::Null);
    }

    #[test]
    fn a_running_tool_shows_its_latest_partial_result_until_it_ends() {
        let mut live = Live::default();
        live.record(&json!({"type": "tool_execution_start", "toolCallId": "a", "toolName": "bash", "args": {}}));
        live.record(&json!({"type": "tool_execution_start", "toolCallId": "b", "toolName": "read", "args": {}}));
        live.record(&json!({"type": "tool_execution_update", "toolCallId": "a", "toolName": "bash", "args": {}, "partialResult": "half"}));
        let both = live.snapshot()["running"].clone();
        live.record(&json!({"type": "tool_execution_end", "toolCallId": "a", "toolName": "bash", "result": "done"}));

        assert_eq!(both[0]["partialResult"], "half");
        assert_eq!(both[1]["toolCallId"], "b");
        assert_eq!(live.snapshot()["running"].as_array().unwrap().len(), 1);
        assert_eq!(live.snapshot()["running"][0]["toolCallId"], "b");
    }

    #[test]
    fn the_queue_is_the_latest_queue_update() {
        let mut live = Live::default();
        live.record(&json!({"type": "queue_update", "steering": ["a", "b"], "followUp": ["c"]}));
        live.record(&json!({"type": "queue_update", "steering": ["b"], "followUp": ["c"]}));

        assert_eq!(live.snapshot()["steering"], json!(["b"]));
        assert_eq!(live.snapshot()["followUp"], json!(["c"]));
    }

    #[test]
    fn a_run_is_working_since_its_first_start_until_it_settles() {
        let mut live = Live::default();
        live.record(&json!({"type": "agent_start"}));
        let since = live.working_since;
        live.record(&json!({"type": "agent_start"}));
        let again = live.working_since;
        live.record(&json!({"type": "agent_settled"}));

        assert!(since.is_some());
        assert_eq!(again, since);
        assert!(!live.working);
    }

    #[test]
    fn every_record_moves_the_sequence_on() {
        let mut live = Live::default();
        let first = live.record(&json!({"type": "agent_start"}));
        let second = live.record(&json!({"type": "turn_start"}));

        assert_eq!((first, second), (1, 2));
        assert_eq!(live.snapshot()["seq"], 2);
    }
}
