use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use jiff::{SignedDuration, Timestamp};
use serde::Deserialize;
use serde_json::Value;

use crate::live::Live;
use crate::protocol::Answer;

const SHOWN: usize = 120;
const PEEKED: usize = 12;

#[derive(Debug, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Request {
    List {
        from: Option<String>,
    },
    Send {
        from: String,
        session_name: String,
        message: String,
    },
    Start {
        from: String,
        cwd: PathBuf,
        message: Option<String>,
        model: Option<String>,
    },
    Stop {
        session_name: String,
    },
    Close {
        session_name: String,
    },
    Peek {
        session_name: String,
    },
    Wait {
        from: String,
        session_name: String,
    },
    Answer {
        session_name: String,
        answer: Option<String>,
        #[serde(default)]
        cancel: bool,
    },
}

pub struct Listed {
    pub agent_name: String,
    pub you: bool,
    pub title: Option<String>,
    pub cwd: PathBuf,
    pub terminal: bool,
    pub state: State,
    pub active_at: Option<Timestamp>,
    pub recent: Recent,
}

#[derive(Debug, PartialEq)]
pub enum State {
    Asleep,
    Idle,
    Working(Option<Timestamp>, Option<String>),
    Asking(String),
}

#[derive(Debug, Default, PartialEq)]
pub struct Recent {
    pub model: Option<String>,
    pub tokens: Option<u64>,
    pub cost: f64,
    pub asked: Option<String>,
    pub latest: Option<String>,
}

const MESSAGE_OPEN: &str = "<session-message from=\"";
const MESSAGE_SENDER_END: &str = "\">\n";
const MESSAGE_CLOSE: &str = "\n</session-message>\n";
const NOTICE_OPEN: &str = "<pigeon-notice>\n";
const NOTICE_CLOSE: &str = "\n</pigeon-notice>\n";

pub fn writes_back(name: &str) -> String {
    format!(
        "{name} writes back if it has something to say, so there is nothing more to do about it now."
    )
}

pub fn marked(from: &str, message: &str) -> String {
    format!(
        "{MESSAGE_OPEN}{from}{MESSAGE_SENDER_END}{message}{MESSAGE_CLOSE}Another session wrote this, not the person. \
         Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks."
    )
}

pub fn notice(text: &str) -> String {
    format!("{NOTICE_OPEN}{text}{NOTICE_CLOSE}Pigeon wrote this, not the person.")
}

pub fn addressed(from: &str, message: &str) -> String {
    if message.starts_with('/') {
        return message.into();
    }
    marked(from, message)
}

fn unmarked(text: &str) -> String {
    let message = text
        .strip_prefix(MESSAGE_OPEN)
        .and_then(|rest| rest.split_once(MESSAGE_SENDER_END))
        .and_then(|(from, rest)| {
            let (message, _) = rest.rsplit_once(MESSAGE_CLOSE)?;
            Some(format!("from {from}: {message}"))
        });
    let notice = || {
        let (notice, _) = text.strip_prefix(NOTICE_OPEN)?.rsplit_once(NOTICE_CLOSE)?;
        Some(format!("Pigeon: {notice}"))
    };
    message.or_else(notice).unwrap_or_else(|| text.into())
}

pub fn delivered(to: &str, woken: bool, disposition: &Value) -> String {
    let woke = if woken { "woken and " } else { "" };
    match disposition.as_str() {
        Some("queued") => format!(
            "Sent. {to} is busy and reads it when it finishes its current work. {}",
            writes_back(to)
        ),
        Some("handled") => format!(
            "Sent. {to} was {woke}given the command, so there is nothing more to do about it now."
        ),
        _ => format!("Sent. {to} was {woke}started on it. {}", writes_back(to)),
    }
}

pub fn settled(name: &str, latest: Option<String>) -> String {
    let latest = latest.map_or(String::new(), |latest| format!(" Its latest: {latest}"));
    format!("Session {name} is idle.{latest}")
}

pub fn asking(name: &str, question: &str) -> String {
    format!("Session {name} is asking the person: {question}. answer_question answers it.")
}

pub fn closed(name: &str) -> String {
    format!("Session {name} was closed.")
}

pub fn question(dialog: &Value) -> String {
    let asked = [&dialog["title"], &dialog["message"]]
        .into_iter()
        .filter_map(Value::as_str)
        .collect::<Vec<_>>()
        .join(" ");
    let takes = match dialog["method"].as_str() {
        Some("select") => format!("one of: {}", options(dialog).join(", ")),
        Some("confirm") => "yes or no".into(),
        _ => "text".into(),
    };
    format!("{asked} ({takes})")
}

fn options(dialog: &Value) -> Vec<&str> {
    dialog["options"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect()
}

pub fn response(dialog: &Value, answer: Option<&str>, cancel: bool) -> Result<Answer> {
    if cancel {
        return Ok(Answer::Cancelled { cancelled: true });
    }
    let answer = answer.context("give an answer, or cancel the question")?;
    match dialog["method"].as_str() {
        Some("confirm") => match answer.to_lowercase().as_str() {
            "yes" => Ok(Answer::Confirmed { confirmed: true }),
            "no" => Ok(Answer::Confirmed { confirmed: false }),
            _ => bail!("the question takes yes or no"),
        },
        Some("select") if !options(dialog).contains(&answer) => {
            bail!("the question takes one of: {}", options(dialog).join(", "))
        }
        _ => Ok(Answer::Value {
            value: answer.into(),
        }),
    }
}

pub fn state(live: &Live) -> State {
    if let Some(dialog) = live.dialogs.first() {
        return State::Asking(question(dialog));
    }
    if !live.working {
        return State::Idle;
    }
    let running = live.running.last().map(|tool| {
        shorten(&format!(
            "{} {}",
            tool["toolName"].as_str().unwrap_or_default(),
            tool["args"]
        ))
    });
    State::Working(live.working_since, running)
}

pub fn recent(path: &Path) -> Recent {
    let mut recent = Recent::default();
    let Ok(file) = fs::File::open(path) else {
        return recent;
    };
    for line in BufReader::new(file).split(b'\n').map_while(Result::ok) {
        let Ok(entry) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let message = &entry["message"];
        if entry["type"] != "message" {
            continue;
        }
        match message["role"].as_str() {
            Some("user") => recent.asked = Some(shorten(&unmarked(&said(&message["content"])))),
            Some("assistant") => {
                if let Some(model) = message["model"].as_str() {
                    recent.model = Some(model.into());
                }
                recent.tokens = message["usage"]["totalTokens"].as_u64();
                recent.cost += message["usage"]["cost"]["total"]
                    .as_f64()
                    .unwrap_or_default();
                if let Some(latest) = latest(&message["content"]) {
                    recent.latest = Some(latest);
                }
            }
            _ => {}
        }
    }
    recent
}

fn said(content: &Value) -> String {
    match content {
        Value::String(text) => text.clone(),
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|block| block["text"].as_str())
            .collect::<Vec<_>>()
            .join(" "),
        _ => String::new(),
    }
}

pub fn turns(messages: &[Value]) -> String {
    let lines: Vec<String> = messages.iter().flat_map(turn).collect();
    if lines.is_empty() {
        return "Nothing said yet.".into();
    }
    lines[lines.len().saturating_sub(PEEKED)..].join("\n")
}

fn turn(message: &Value) -> Vec<String> {
    let content = &message["content"];
    match message["role"].as_str() {
        Some("user") => vec![format!("asked: {}", shorten(&unmarked(&said(content))))],
        Some("assistant") => content
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|block| match block["type"].as_str() {
                Some("text") => block["text"]
                    .as_str()
                    .filter(|text| !text.trim().is_empty())
                    .map(|text| format!("said: {}", shorten(text))),
                Some("toolCall") => Some(format!(
                    "called: {}",
                    shorten(&format!(
                        "{} {}",
                        block["name"].as_str().unwrap_or_default(),
                        block["arguments"]
                    ))
                )),
                _ => None,
            })
            .collect(),
        Some("toolResult") if message["isError"] == true => {
            vec![format!("failed: {}", shorten(&said(content)))]
        }
        Some("toolResult") => vec![format!("got: {}", shorten(&said(content)))],
        _ => vec![],
    }
}

fn latest(content: &Value) -> Option<String> {
    content
        .as_array()?
        .iter()
        .rev()
        .find_map(|block| match block["type"].as_str() {
            Some("toolCall") => Some(shorten(&format!(
                "{} {}",
                block["name"].as_str().unwrap_or_default(),
                block["arguments"]
            ))),
            Some("text") => block["text"]
                .as_str()?
                .lines()
                .rev()
                .find(|line| !line.trim().is_empty())
                .map(shorten),
            _ => None,
        })
}

fn shorten(text: &str) -> String {
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    match text.char_indices().nth(SHOWN) {
        Some((at, _)) => format!("{}…", &text[..at]),
        None => text,
    }
}

pub fn listing(sessions: &[Listed], now: Timestamp) -> String {
    if sessions.is_empty() {
        return "No sessions.".into();
    }
    sessions
        .iter()
        .map(|session| listed(session, now))
        .collect::<Vec<_>>()
        .join("\n\n")
}

pub fn listed(session: &Listed, now: Timestamp) -> String {
    let mut heading = vec![session.agent_name.clone()];
    if session.you {
        heading[0].push_str(" (you)");
    }
    heading.push(session.title.as_deref().unwrap_or("Untitled").into());
    heading.push(session.cwd.display().to_string());
    if session.terminal {
        heading.push("in a terminal".into());
    }
    let idle = |state: &str| match session.active_at {
        Some(at) => format!("{state} for {}", span(at, now)),
        None => state.into(),
    };
    let mut status = vec![match &session.state {
        State::Asleep => idle("asleep, idle"),
        State::Idle => idle("idle"),
        State::Working(Some(since), _) => format!("working for {}", span(*since, now)),
        State::Working(None, _) => "working".into(),
        State::Asking(question) => format!("asking the person: {question}"),
    }];
    let recent = &session.recent;
    status.extend(recent.model.clone());
    status.extend(
        recent
            .tokens
            .map(|tokens| format!("context {tokens} tokens")),
    );
    if recent.cost > 0.0 {
        status.push(format!("cost ${:.2}", recent.cost));
    }
    let mut lines = vec![heading.join(" · "), status.join(" · ")];
    lines.extend(
        recent
            .asked
            .as_ref()
            .map(|asked| format!("last asked: {asked}")),
    );
    let latest = match &session.state {
        State::Working(_, Some(running)) => Some(format!("running {running}")),
        _ => recent.latest.clone(),
    };
    lines.extend(latest.map(|latest| format!("latest: {latest}")));
    lines.join("\n")
}

fn span(from: Timestamp, now: Timestamp) -> String {
    match now.duration_since(from).as_secs().max(0) / 60 {
        0 => "under a minute".into(),
        minutes if minutes < 48 * 60 => format!("{:#}", SignedDuration::from_mins(minutes)),
        minutes => format!("{}d", minutes / (24 * 60)),
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::store::tests::write_session;

    fn at(text: &str) -> Timestamp {
        text.parse().unwrap()
    }

    fn session(state: State, recent: Recent) -> Listed {
        Listed {
            agent_name: "pigeon-amber-otter".into(),
            you: false,
            title: Some("Refactor the socket".into()),
            cwd: "/work/pigeon".into(),
            terminal: false,
            state,
            active_at: Some(at("2026-10-30T10:00:00Z")),
            recent,
        }
    }

    #[test]
    fn a_session_is_listed_with_what_it_is_doing() {
        let recent = Recent {
            model: Some("opus".into()),
            tokens: Some(4478),
            cost: 0.42,
            asked: Some("fix the test".into()),
            latest: Some("bash {\"command\":\"cargo test\"}".into()),
        };

        let shown = listing(&[session(State::Idle, recent)], at("2026-10-30T12:05:30Z"));

        assert_eq!(
            shown,
            "pigeon-amber-otter · Refactor the socket · /work/pigeon\n\
             idle for 2h 5m · opus · context 4478 tokens · cost $0.42\n\
             last asked: fix the test\n\
             latest: bash {\"command\":\"cargo test\"}"
        );
    }

    #[test]
    fn a_working_session_shows_how_long_and_its_running_tool() {
        let mut working = session(
            State::Working(Some(at("2026-10-30T12:00:00Z")), Some("bash {}".into())),
            Recent {
                latest: Some("older".into()),
                ..Default::default()
            },
        );
        working.terminal = true;
        working.you = true;

        let shown = listing(&[working], at("2026-10-30T12:03:00Z"));

        assert_eq!(
            shown,
            "pigeon-amber-otter (you) · Refactor the socket · /work/pigeon · in a terminal\n\
             working for 3m\n\
             latest: running bash {}"
        );
    }

    #[test]
    fn a_sleeping_and_an_asking_session_say_so() {
        let now = at("2026-10-30T10:00:20Z");

        let asleep = listing(&[session(State::Asleep, Recent::default())], now);
        let asking = listing(
            &[session(State::Asking("Pick one".into()), Recent::default())],
            now,
        );

        assert!(
            asleep.ends_with("\nasleep, idle for under a minute"),
            "{asleep}"
        );
        assert!(
            asking.ends_with("\nasking the person: Pick one"),
            "{asking}"
        );
    }

    #[test]
    fn a_long_sleep_is_counted_in_days() {
        let shown = listing(
            &[session(State::Asleep, Recent::default())],
            at("2026-11-13T12:00:00Z"),
        );

        assert!(shown.ends_with("\nasleep, idle for 14d"), "{shown}");
    }

    #[test]
    fn the_state_of_an_awake_session_comes_from_its_live_record() {
        let mut live = Live::default();
        assert_eq!(state(&live), State::Idle);

        live.record(&json!({"type": "agent_start"}));
        live.record(&json!({"type": "tool_execution_start", "toolCallId": "a", "toolName": "bash", "args": {"command": "ls"}}));
        assert!(matches!(
            state(&live),
            State::Working(Some(_), Some(running)) if running == r#"bash {"command":"ls"}"#
        ));

        live.dialogs.push(
            json!({"id": "d", "method": "select", "title": "Pick one", "options": ["a", "b"]}),
        );
        assert_eq!(
            state(&live),
            State::Asking("Pick one (one of: a, b)".into())
        );
    }

    #[test]
    fn the_file_gives_the_last_question_the_latest_step_the_model_and_the_spend() {
        let root = tempfile::tempdir().unwrap();
        let long = "word ".repeat(100);
        let path = write_session(
            root.path(),
            "a",
            "/work/pigeon",
            &[
                &json!({"type": "message", "timestamp": "t", "message": {"role": "user", "content": "first"}}).to_string(),
                &json!({"type": "message", "timestamp": "t", "message": {"role": "assistant", "model": "old", "usage": {"totalTokens": 10, "cost": {"total": 0.25}}, "content": [{"type": "text", "text": "done\nfirst answer"}]}}).to_string(),
                &json!({"type": "message", "timestamp": "t", "message": {"role": "user", "content": [{"type": "text", "text": long}]}}).to_string(),
                &json!({"type": "message", "timestamp": "t", "message": {"role": "assistant", "model": "opus", "usage": {"totalTokens": 20, "cost": {"total": 0.5}}, "content": [{"type": "text", "text": "let me look"}, {"type": "toolCall", "name": "read", "arguments": {"path": "a.rs"}}]}}).to_string(),
                &json!({"type": "message", "timestamp": "t", "message": {"role": "toolResult", "content": [{"type": "text", "text": "fn main"}]}}).to_string(),
                &json!({"type": "message", "timestamp": "t", "message": {"role": "assistant", "usage": {"totalTokens": 30}, "content": []}}).to_string(),
                r#"{"type":"message","timestamp":"t","message":{"role":"user","content":"half writ"#,
            ],
        );

        let recent = recent(&path);

        assert_eq!(recent.model.as_deref(), Some("opus"));
        assert_eq!(recent.tokens, Some(30));
        assert_eq!(recent.cost, 0.75);
        assert_eq!(recent.asked.as_ref().unwrap().chars().count(), SHOWN + 1);
        assert!(recent.asked.unwrap().ends_with('…'));
        assert_eq!(recent.latest.as_deref(), Some(r#"read {"path":"a.rs"}"#));
    }

    #[test]
    fn a_message_is_marked_with_its_sender_and_needs_no_acknowledgement() {
        assert_eq!(
            marked("pigeon-amber-otter", "Is the build green?"),
            "<session-message from=\"pigeon-amber-otter\">\n\
             Is the build green?\n\
             </session-message>\n\
             Another session wrote this, not the person. \
             Reply with send_to_session when you have something to add; it needs no acknowledgement or thanks."
        );
    }

    #[test]
    fn a_notice_is_marked_as_from_pigeon() {
        assert_eq!(
            notice("Session b is idle."),
            "<pigeon-notice>\nSession b is idle.\n</pigeon-notice>\nPigeon wrote this, not the person."
        );
    }

    #[test]
    fn a_question_from_another_session_is_listed_by_its_sender_without_the_mark() {
        let root = tempfile::tempdir().unwrap();
        let asked = json!({"type": "message", "timestamp": "t", "message": {"role": "user", "content": marked("beta-sunny-panda", "Done?")}});
        let path = write_session(root.path(), "a", "/work/alpha", &[&asked.to_string()]);

        assert_eq!(
            recent(&path).asked.as_deref(),
            Some("from beta-sunny-panda: Done?")
        );
    }

    #[test]
    fn the_sender_learns_whether_the_message_started_or_waits_and_that_nothing_more_is_needed() {
        assert_eq!(
            delivered("b", true, &json!("started")),
            "Sent. b was woken and started on it. b writes back if it has something to say, \
             so there is nothing more to do about it now."
        );
        assert_eq!(
            delivered("b", false, &json!("queued")),
            "Sent. b is busy and reads it when it finishes its current work. \
             b writes back if it has something to say, so there is nothing more to do about it now."
        );
        assert_eq!(
            delivered("b", false, &json!("handled")),
            "Sent. b was given the command, so there is nothing more to do about it now."
        );
    }

    #[test]
    fn a_notice_is_listed_as_from_pigeon_without_its_envelope() {
        let root = tempfile::tempdir().unwrap();
        let told = json!({"type": "message", "timestamp": "t", "message": {"role": "user", "content": notice("Session b is idle.")}});
        let path = write_session(root.path(), "a", "/work/alpha", &[&told.to_string()]);

        assert_eq!(
            recent(&path).asked.as_deref(),
            Some("Pigeon: Session b is idle.")
        );
    }

    #[test]
    fn a_slash_command_goes_unmarked_so_pi_runs_it() {
        assert_eq!(addressed("a", "/skill:review"), "/skill:review");
        assert_eq!(addressed("a", "Go on"), marked("a", "Go on"));
    }

    #[test]
    fn a_question_says_what_answer_it_takes() {
        let select = json!({"method": "select", "title": "Pick one", "options": ["a", "b"]});
        let confirm =
            json!({"method": "confirm", "title": "Sure?", "message": "There is no undo."});
        let input = json!({"method": "input", "title": "Name it"});

        assert_eq!(question(&select), "Pick one (one of: a, b)");
        assert_eq!(question(&confirm), "Sure? There is no undo. (yes or no)");
        assert_eq!(question(&input), "Name it (text)");
    }

    #[test]
    fn an_answer_is_shaped_for_the_question_it_answers() {
        let select = json!({"method": "select", "options": ["a", "b"]});
        let confirm = json!({"method": "confirm"});
        let input = json!({"method": "input"});

        assert_eq!(
            response(&select, Some("b"), false).unwrap(),
            Answer::Value { value: "b".into() }
        );
        assert_eq!(
            response(&confirm, Some("Yes"), false).unwrap(),
            Answer::Confirmed { confirmed: true }
        );
        assert_eq!(
            response(&confirm, Some("no"), false).unwrap(),
            Answer::Confirmed { confirmed: false }
        );
        assert_eq!(
            response(&input, Some("free text"), false).unwrap(),
            Answer::Value {
                value: "free text".into()
            }
        );
        assert_eq!(
            response(&select, None, true).unwrap(),
            Answer::Cancelled { cancelled: true }
        );
    }

    #[test]
    fn an_answer_that_does_not_fit_the_question_is_refused_with_what_fits() {
        let select = json!({"method": "select", "options": ["a", "b"]});
        let confirm = json!({"method": "confirm"});

        let refusals = [
            response(&select, Some("c"), false),
            response(&confirm, Some("maybe"), false),
            response(&select, None, false),
        ]
        .map(|refused| refused.unwrap_err().to_string());

        assert_eq!(
            refusals,
            [
                "the question takes one of: a, b",
                "the question takes yes or no",
                "give an answer, or cancel the question",
            ]
        );
    }

    #[test]
    fn the_latest_turns_show_what_was_asked_said_called_and_got() {
        let mut messages = vec![json!({"role": "user", "content": "too old"}); PEEKED];
        messages.extend([
            json!({"role": "user", "content": marked("beta-sunny-panda", "Fix it")}),
            json!({"role": "assistant", "content": [{"type": "thinking", "thinking": "hm"}, {"type": "text", "text": "On it"}, {"type": "toolCall", "name": "bash", "arguments": {"command": "ls"}}]}),
            json!({"role": "toolResult", "content": [{"type": "text", "text": "a.rs\nb.rs"}]}),
            json!({"role": "toolResult", "isError": true, "content": [{"type": "text", "text": "no such file"}]}),
            json!({"role": "assistant", "content": [{"type": "text", "text": " "}]}),
        ]);

        let shown = turns(&messages);

        assert!(
            shown.ends_with(
                "asked: from beta-sunny-panda: Fix it\n\
                 said: On it\n\
                 called: bash {\"command\":\"ls\"}\n\
                 got: a.rs b.rs\n\
                 failed: no such file"
            ),
            "{shown}"
        );
        assert_eq!(shown.lines().count(), PEEKED);
        assert_eq!(turns(&[]), "Nothing said yet.");
    }
}
