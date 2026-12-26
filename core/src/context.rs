//! Pi 1.4.0's `get_messages`, rebuilt from a session file by the rules of its
//! `docs/session-format.md` ("Context Building"). The fixtures in `fixtures/pi-1.4.0`
//! are that Pi's own answers; recheck them when Pi changes.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

use anyhow::Result;
use serde_json::{Value, json};

pub fn messages(path: &Path) -> Result<Vec<Value>> {
    let entries: Vec<Value> = fs::read(path)?
        .split(|byte| *byte == b'\n')
        .filter_map(|line| serde_json::from_slice::<Value>(line).ok())
        .filter(|entry| entry["type"] != "session")
        .collect();
    let branch = branch(&entries);
    let edits: HashMap<&str, &Value> = branch
        .iter()
        .filter(|entry| entry["type"] == "context_edit")
        .filter_map(|entry| Some((entry["targetId"].as_str()?, &entry["replacement"])))
        .collect();
    Ok(compacted(branch)
        .into_iter()
        .flat_map(|entry| message(entry, &edits))
        .collect())
}

fn branch(entries: &[Value]) -> Vec<&Value> {
    let by_id: HashMap<&str, &Value> = entries
        .iter()
        .filter_map(|entry| Some((entry["id"].as_str()?, entry)))
        .collect();
    let mut branch: Vec<&Value> = std::iter::successors(entries.last(), |entry| {
        by_id.get(entry["parentId"].as_str()?).copied()
    })
    .collect();
    branch.reverse();
    branch
}

fn compacted(branch: Vec<&Value>) -> Vec<&Value> {
    let Some(at) = branch
        .iter()
        .rposition(|entry| entry["type"] == "compaction")
    else {
        return branch;
    };
    let compaction = branch[at];
    let kept = branch[..at]
        .iter()
        .position(|entry| entry["id"] == compaction["firstKeptEntryId"])
        .unwrap_or(at);
    std::iter::once(compaction)
        .chain(
            branch[kept..at].iter().copied().filter(|entry| {
                entry["type"] != "compaction" && entry["message"]["role"] != "system"
            }),
        )
        .chain(branch[at + 1..].iter().copied())
        .collect()
}

fn message(entry: &Value, edits: &HashMap<&str, &Value>) -> Vec<Value> {
    let timestamp = entry["timestamp"]
        .as_str()
        .and_then(|timestamp| timestamp.parse::<jiff::Timestamp>().ok())
        .map(|timestamp| timestamp.as_millisecond());
    let message = match entry["type"].as_str() {
        Some("message") => entry["message"].clone(),
        Some("custom_message") => {
            let mut message = json!({
                "role": "custom",
                "customType": entry["customType"],
                "content": entry["content"],
                "display": entry["display"],
                "timestamp": timestamp,
            });
            if let Some(details) = entry.get("details") {
                message["details"] = details.clone();
            }
            message
        }
        Some("branch_summary") => json!({
            "role": "branchSummary",
            "summary": entry["summary"],
            "fromId": entry["fromId"],
            "timestamp": timestamp,
        }),
        Some("compaction") => {
            let summary = json!({
                "role": "compactionSummary",
                "summary": entry["summary"],
                "tokensBefore": entry["tokensBefore"],
                "timestamp": timestamp,
            });
            return entry
                .get("systemMessage")
                .cloned()
                .into_iter()
                .chain([summary])
                .collect();
        }
        _ => return vec![],
    };
    match entry["id"].as_str().and_then(|id| edits.get(id)) {
        None => vec![message],
        Some(Value::Null) => vec![],
        Some(replacement) => vec![replaced(message, &replacement["content"])],
    }
}

fn replaced(mut message: Value, content: &Value) -> Value {
    message["content"] = match (message["role"].as_str(), content) {
        (Some("assistant" | "toolResult"), Value::String(text)) => {
            json!([{"type": "text", "text": text}])
        }
        _ => content.clone(),
    };
    message
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;
    use crate::store::tests::write_session;

    fn recorded(name: &str) -> (PathBuf, Vec<Value>) {
        let fixtures = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("fixtures/pi-1.4.0");
        let messages = fs::read_to_string(fixtures.join(format!("{name}.messages.json"))).unwrap();
        (
            fixtures.join(format!("{name}.jsonl")),
            serde_json::from_str(&messages).unwrap(),
        )
    }

    #[test]
    fn rebuilds_what_pi_returns_for_a_compacted_edited_and_branched_session() {
        let (session, returned) = recorded("compacted");

        assert_eq!(messages(&session).unwrap(), returned);
    }

    #[test]
    fn rebuilds_what_pi_returns_when_a_second_compaction_keeps_entries_from_before_the_first() {
        let (session, returned) = recorded("compacted-twice");

        assert_eq!(messages(&session).unwrap(), returned);
    }

    #[test]
    fn rebuilds_what_pi_returns_after_a_compaction_that_keeps_nothing() {
        let (session, returned) = recorded("retained-none");

        assert_eq!(messages(&session).unwrap(), returned);
    }

    #[test]
    fn leaves_out_a_last_line_still_being_written() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(
            root.path(),
            "a",
            "/work/one",
            &[
                r#"{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{"role":"user","content":"hello"}}"#,
            ],
        );
        let written = fs::read_to_string(&path).unwrap();
        fs::write(
            &path,
            written + r#"{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"assi"#,
        )
        .unwrap();

        assert_eq!(
            messages(&path).unwrap(),
            vec![json!({"role": "user", "content": "hello"})]
        );
    }
}
