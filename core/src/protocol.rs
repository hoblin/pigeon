use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

pub const VERSION: u64 = 1;

#[derive(Debug, Deserialize, PartialEq)]
#[serde(tag = "cmd", rename_all = "snake_case")]
pub enum Command {
    Hello,
    Sessions,
    Start {
        cwd: PathBuf,
    },
    Resume {
        session_id: String,
    },
    Prompt {
        session_id: String,
        text: String,
        #[serde(default)]
        images: Vec<String>,
    },
    Steer {
        session_id: String,
        text: String,
        #[serde(default)]
        images: Vec<String>,
    },
    FollowUp {
        session_id: String,
        text: String,
        #[serde(default)]
        images: Vec<String>,
    },
    Transcribe {
        audio: String,
    },
    History {
        session_id: String,
    },
    Images {
        session_id: String,
        images: Vec<String>,
    },
    Abort {
        session_id: String,
    },
    Close {
        session_id: String,
    },
    Archive {
        session_id: String,
    },
    Restore {
        session_id: String,
    },
    Delete {
        session_id: String,
    },
    Answer {
        session_id: String,
        dialog_id: String,
        #[serde(flatten)]
        answer: Answer,
    },
    Models {
        session_id: String,
    },
    SetModel {
        session_id: String,
        provider: String,
        model_id: String,
    },
    ThinkingLevels {
        session_id: String,
    },
    SetThinkingLevel {
        session_id: String,
        level: String,
    },
    Compact {
        session_id: String,
        instructions: Option<String>,
    },
    Commands {
        session_id: String,
    },
    Bash {
        session_id: String,
        command: String,
    },
    AbortBash {
        session_id: String,
    },
    State {
        session_id: String,
    },
    Stats {
        session_id: String,
    },
}

#[derive(Debug, Deserialize, Serialize, PartialEq)]
#[serde(untagged)]
pub enum Answer {
    Value { value: String },
    Confirmed { confirmed: bool },
    Cancelled { cancelled: bool },
}

#[derive(Debug, Deserialize, PartialEq)]
pub struct Request {
    pub id: Value,
    #[serde(flatten)]
    pub command: Command,
}

impl Request {
    pub fn parse(text: &str) -> Result<Self, Value> {
        serde_json::from_str::<Self>(text).map_err(|error| {
            let id = serde_json::from_str::<Value>(text)
                .ok()
                .and_then(|value| value.get("id").cloned())
                .unwrap_or(Value::Null);
            failure(id, &error.to_string())
        })
    }
}

pub fn success(id: Value, payload: Map<String, Value>) -> Value {
    let mut reply = payload;
    reply.insert("id".into(), id);
    reply.insert("ok".into(), Value::Bool(true));
    Value::Object(reply)
}

pub fn failure(id: Value, error: &str) -> Value {
    json!({"id": id, "ok": false, "error": error})
}

pub fn event(name: &str, payload: Map<String, Value>) -> Value {
    let mut event = Map::new();
    event.insert("event".into(), Value::String(name.into()));
    event.extend(payload);
    Value::Object(event)
}

pub fn object(value: Value) -> Map<String, Value> {
    match value {
        Value::Object(map) => map,
        _ => Map::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_answer_without_a_choice_is_refused() {
        let reply = Request::parse(r#"{"id":5,"cmd":"answer","session_id":"s1","dialog_id":"d1"}"#)
            .unwrap_err();

        assert_eq!(reply["id"], 5);
        assert_eq!(reply["ok"], false);
    }

    #[test]
    fn an_unknown_command_is_refused_under_its_own_id() {
        let reply = Request::parse(r#"{"id":7,"cmd":"fly"}"#).unwrap_err();

        assert_eq!(reply["id"], 7);
        assert_eq!(reply["ok"], false);
        assert!(reply["error"].as_str().unwrap().contains("fly"));
    }

    #[test]
    fn a_missing_field_is_refused_under_its_own_id() {
        let reply = Request::parse(r#"{"id":8,"cmd":"close"}"#).unwrap_err();

        assert_eq!(reply["id"], 8);
        assert!(reply["error"].as_str().unwrap().contains("session_id"));
    }

    #[test]
    fn text_that_is_not_json_is_refused_without_an_id() {
        let reply = Request::parse("hello").unwrap_err();

        assert_eq!(reply["id"], Value::Null);
        assert_eq!(reply["ok"], false);
    }

    #[test]
    fn success_merges_payload_and_keeps_its_own_id_and_ok() {
        let reply = success(json!(1), object(json!({"id": 9, "ok": false, "n": 2})));

        assert_eq!(reply, json!({"id": 1, "ok": true, "n": 2}));
    }

    #[test]
    fn an_event_carries_no_id() {
        let event = event("closed", object(json!({"session_id": "s1"})));

        assert_eq!(event, json!({"event": "closed", "session_id": "s1"}));
    }
}
