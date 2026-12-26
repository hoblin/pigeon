use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;

use anyhow::{Context, Result, bail};
use serde::Deserialize;

use crate::store::{self, Stored};

const MAX_HITS: usize = 5;
const MAX_KEYWORDS: usize = 8;
const SNIPPET_RADIUS: usize = 150;
const REACH: usize = 5;

#[derive(Debug, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Request {
    Search {
        keywords: String,
        except: Option<String>,
    },
    Read {
        session_id: String,
        line: usize,
    },
}

pub fn answer(root: &Path, request: Request) -> Result<String> {
    match request {
        Request::Search { keywords, except } => Ok(search(root, &keywords, except.as_deref())),
        Request::Read { session_id, line } => read(root, &session_id, line),
    }
}

#[derive(Debug, PartialEq)]
struct Turn {
    line: usize,
    at: String,
    who: &'static str,
    text: String,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Entry {
    Message {
        timestamp: String,
        message: Message,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(tag = "role", rename_all = "snake_case")]
enum Message {
    User {
        content: Content,
    },
    Assistant {
        content: Vec<Block>,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Content {
    Text(String),
    Blocks(Vec<Block>),
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Block {
    Text {
        text: String,
    },
    Image {},
    #[serde(other)]
    Other,
}

fn turns(path: &Path) -> Result<Vec<Turn>> {
    let mut turns = Vec::new();
    for (index, line) in BufReader::new(fs::File::open(path)?)
        .split(b'\n')
        .enumerate()
    {
        let Ok(Entry::Message { timestamp, message }) = serde_json::from_slice(&line?) else {
            continue;
        };
        let (who, blocks) = match message {
            Message::User {
                content: Content::Text(text),
            } => ("Person", vec![Block::Text { text }]),
            Message::User {
                content: Content::Blocks(blocks),
            } => ("Person", blocks),
            Message::Assistant { content } => ("Assistant", content),
            Message::Other => continue,
        };
        let text = said(blocks);
        if !text.is_empty() {
            turns.push(Turn {
                line: index + 1,
                at: timestamp,
                who,
                text,
            });
        }
    }
    Ok(turns)
}

fn said(blocks: Vec<Block>) -> String {
    blocks
        .into_iter()
        .filter_map(|block| match block {
            Block::Text { text } => Some(text.trim().to_string()),
            Block::Image {} => Some("[image]".into()),
            Block::Other => None,
        })
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n")
}

fn search(root: &Path, keywords: &str, except: Option<&str>) -> String {
    let mut given: Vec<String> = Vec::new();
    for word in keywords.split_whitespace().map(|word| {
        word.trim_matches(|c: char| !c.is_alphanumeric())
            .to_lowercase()
    }) {
        if !word.is_empty() && !given.contains(&word) {
            given.push(word);
        }
    }
    if given.is_empty() {
        return "Give keywords to search for.".into();
    }
    let words = &given[..given.len().min(MAX_KEYWORDS)];
    let sessions: Vec<Stored> = store::list(root)
        .into_iter()
        .filter(|stored| Some(stored.id.as_str()) != except)
        .collect();
    let mut hits: Vec<(usize, &Stored, Turn)> = sessions
        .iter()
        .flat_map(|stored| {
            turns(&stored.path)
                .unwrap_or_default()
                .into_iter()
                .map(move |turn| (stored, turn))
        })
        .filter_map(|(stored, turn)| {
            let lowered = turn.text.to_lowercase();
            let score = words.iter().filter(|word| lowered.contains(*word)).count();
            (score > 0).then_some((score, stored, turn))
        })
        .collect();
    hits.sort_by(|first, second| (second.0, &second.2.at).cmp(&(first.0, &first.2.at)));

    let mut notes = Vec::new();
    if hits.len() > MAX_HITS {
        notes.push(format!(
            "{} more matches; search with more specific keywords.",
            hits.len() - MAX_HITS
        ));
    }
    if given.len() > MAX_KEYWORDS {
        notes.push(format!(
            "Only the first {MAX_KEYWORDS} keywords were searched; search again with the rest."
        ));
    }
    if hits.is_empty() {
        return std::iter::once("Nothing found in earlier sessions.".to_string())
            .chain(notes)
            .collect::<Vec<_>>()
            .join(" ");
    }
    hits.iter()
        .take(MAX_HITS)
        .map(|(_, stored, turn)| {
            format!(
                "{}\nsession {}, line {}\n{}: {}",
                place(stored, &turn.at),
                stored.id,
                turn.line,
                turn.who,
                snippet(&turn.text, words)
            )
        })
        .chain(notes)
        .collect::<Vec<_>>()
        .join("\n\n")
}

fn place(stored: &Stored, at: &str) -> String {
    format!(
        "{} · {} · {at}",
        stored.name.as_deref().unwrap_or("Unnamed"),
        stored.cwd.display()
    )
}

fn snippet(text: &str, words: &[String]) -> String {
    let chars: Vec<char> = text
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .collect();
    let mut lowered = String::new();
    let mut origin = Vec::new();
    for (index, char) in chars.iter().enumerate() {
        for lower in char.to_lowercase() {
            lowered.push(lower);
            origin.extend(std::iter::repeat_n(index, lower.len_utf8()));
        }
    }
    let at = words
        .iter()
        .filter_map(|word| lowered.find(word.as_str()))
        .min()
        .map_or(0, |found| origin[found]);
    let from = at.saturating_sub(SNIPPET_RADIUS);
    let to = (at + SNIPPET_RADIUS).min(chars.len());
    let mut shown: String = chars[from..to].iter().collect();
    if from > 0 {
        shown.insert(0, '…');
    }
    if to < chars.len() {
        shown.push('…');
    }
    shown
}

fn read(root: &Path, session_id: &str, line: usize) -> Result<String> {
    let stored = store::find(root, session_id).with_context(|| {
        format!("no session {session_id}; search_sessions gives the session_id of each hit")
    })?;
    let turns = turns(&stored.path)?;
    if turns.is_empty() {
        bail!("session {session_id} holds no conversation");
    }
    let at = turns
        .iter()
        .rposition(|turn| turn.line <= line)
        .unwrap_or(0);
    let from = at.saturating_sub(REACH);
    let to = (at + REACH + 1).min(turns.len());
    let mut shown = vec![format!(
        "{}\nsession {}, turns {}–{to} of {}",
        place(&stored, &turns[from].at),
        stored.id,
        from + 1,
        turns.len()
    )];
    shown.extend(turns[from..to].iter().map(|turn| {
        format!(
            "line {} · {}\n{}: {}",
            turn.line, turn.at, turn.who, turn.text
        )
    }));
    if from > 0 || to < turns.len() {
        shown.push("Read again from the first or last line shown to page up or down.".into());
    }
    Ok(shown.join("\n\n"))
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;
    use crate::store::tests::write_session;

    fn person(id: &str, at: &str, text: &str) -> String {
        format!(
            r#"{{"type":"message","id":"{id}","parentId":null,"timestamp":"{at}","message":{{"role":"user","content":"{text}","timestamp":1}}}}"#
        )
    }

    fn assistant(id: &str, at: &str, text: &str) -> String {
        format!(
            r#"{{"type":"message","id":"{id}","parentId":null,"timestamp":"{at}","message":{{"role":"assistant","content":[{{"type":"text","text":"{text}"}}],"stopReason":"stop","timestamp":1}}}}"#
        )
    }

    fn session(root: &Path, id: &str, lines: &[String]) -> std::path::PathBuf {
        let lines: Vec<&str> = lines.iter().map(String::as_str).collect();
        write_session(root, id, "/work/one", &lines)
    }

    fn conversation(count: usize) -> Vec<String> {
        (1..=count)
            .map(|turn| {
                person(
                    &turn.to_string(),
                    "2026-10-29T10:00:00.000Z",
                    &format!("turn {turn}"),
                )
            })
            .collect()
    }

    #[test]
    fn keeps_what_the_person_and_the_assistant_said() {
        let root = tempfile::tempdir().unwrap();
        let path = session(
            root.path(),
            "a",
            &[
                person("1", "2026-10-29T10:01:00.000Z", "Which store layout?"),
                r#"{"type":"message","id":"2","parentId":"1","timestamp":"2026-10-29T10:02:00.000Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Both layouts."},{"type":"toolCall","id":"c","name":"read","arguments":{}}],"stopReason":"toolUse","timestamp":1}}"#.into(),
                r#"{"type":"message","id":"3","parentId":"2","timestamp":"2026-10-29T10:03:00.000Z","message":{"role":"user","content":[{"type":"text","text":"Like this"},{"type":"image","data":"AAAA","mimeType":"image/png"}],"timestamp":1}}"#.into(),
            ],
        );

        assert_eq!(
            turns(&path).unwrap(),
            vec![
                Turn {
                    line: 2,
                    at: "2026-10-29T10:01:00.000Z".into(),
                    who: "Person",
                    text: "Which store layout?".into()
                },
                Turn {
                    line: 3,
                    at: "2026-10-29T10:02:00.000Z".into(),
                    who: "Assistant",
                    text: "Both layouts.".into()
                },
                Turn {
                    line: 4,
                    at: "2026-10-29T10:03:00.000Z".into(),
                    who: "Person",
                    text: "Like this\n\n[image]".into()
                },
            ]
        );
    }

    #[test]
    fn drops_tool_results_system_prompts_bookkeeping_and_silent_replies() {
        let root = tempfile::tempdir().unwrap();
        let path = session(
            root.path(),
            "a",
            &[
                r#"{"type":"model_change","id":"1","parentId":null,"timestamp":"t","provider":"p","modelId":"m"}"#.into(),
                r#"{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"system","content":[],"sections":{}}}"#.into(),
                r#"{"type":"message","id":"3","parentId":"2","timestamp":"t","message":{"role":"toolResult","toolCallId":"c","toolName":"read","content":[{"type":"text","text":"file body"}],"isError":false}}"#.into(),
                r#"{"type":"message","id":"4","parentId":"3","timestamp":"t","message":{"role":"assistant","content":[{"type":"toolCall","id":"c","name":"read","arguments":{}}],"stopReason":"toolUse"}}"#.into(),
                r#"{"type":"message","id":"5","parentId":"4","timestamp":"t","message":{"role":"bashExecution","command":"ls","output":"x","exitCode":0}}"#.into(),
                r#"{"type":"session_info","id":"6","parentId":"5","timestamp":"t","name":"n"}"#.into(),
                r#"{"type":"compaction","id":"7","parentId":"6","timestamp":"t","summary":"s","firstKeptEntryId":"1","tokensBefore":1}"#.into(),
            ],
        );

        assert!(turns(&path).unwrap().is_empty());
    }

    #[test]
    fn a_session_still_being_written_is_found_up_to_its_last_whole_line() {
        let root = tempfile::tempdir().unwrap();
        let path = session(root.path(), "a", &[person("1", "t", "done")]);
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        file.write_all(b"{\"type\":\"message\",\"id\":\"2\",\"message\":{\"role\":\"user\",\"content\":\"half \xd0")
            .unwrap();

        assert_eq!(
            search(root.path(), "done half", None),
            "Unnamed · /work/one · t\nsession a, line 2\nPerson: done"
        );
    }

    #[test]
    fn keywords_match_without_the_punctuation_around_them() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &[person("1", "t", "the socket")]);

        assert!(search(root.path(), "\"socket,\"", None).contains("session a"));
    }

    #[test]
    fn a_snippet_finds_the_match_in_text_that_grows_when_lowercased() {
        let text = format!("{} needle {}", "İ".repeat(400), "y".repeat(500));

        let shown = snippet(&text, &["needle".into()]);

        assert!(shown.starts_with('…') && shown.ends_with('…'));
        assert!(shown.contains("needle"));
    }

    #[test]
    fn search_finds_the_turn_with_its_session_and_place() {
        let root = tempfile::tempdir().unwrap();
        session(
            root.path(),
            "a",
            &[
                r#"{"type":"session_info","id":"0","parentId":null,"timestamp":"t","name":"Store layout"}"#.into(),
                person("1", "2026-10-29T10:01:00.000Z", "Should the store read flat files?"),
                assistant("2", "2026-10-29T10:02:00.000Z", "Yes, both layouts."),
            ],
        );

        assert_eq!(
            search(root.path(), "FLAT", None),
            "Store layout · /work/one · 2026-10-29T10:01:00.000Z\nsession a, line 3\nPerson: Should the store read flat files?"
        );
    }

    #[test]
    fn search_ranks_more_keywords_first_then_the_newest() {
        let root = tempfile::tempdir().unwrap();
        session(
            root.path(),
            "a",
            &[
                person("1", "2026-10-01T00:00:00.000Z", "socket only, old"),
                person("2", "2026-10-20T00:00:00.000Z", "socket only, new"),
                person("3", "2026-09-01T00:00:00.000Z", "socket and recall"),
            ],
        );

        let lines: Vec<String> = search(root.path(), "socket recall", None)
            .lines()
            .filter(|line| line.starts_with("Person"))
            .map(String::from)
            .collect();

        assert_eq!(
            lines,
            vec![
                "Person: socket and recall",
                "Person: socket only, new",
                "Person: socket only, old"
            ]
        );
    }

    #[test]
    fn search_leaves_out_the_session_asking() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &[person("1", "t", "the socket")]);
        session(root.path(), "b", &[person("1", "t", "the socket")]);

        let found = search(root.path(), "socket", Some("a"));

        assert!(found.contains("session b"));
        assert!(!found.contains("session a"));
    }

    #[test]
    fn search_shows_the_best_five_and_counts_the_rest() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &conversation(7));

        let found = search(root.path(), "turn", None);

        assert_eq!(found.matches("Person: turn").count(), 5);
        assert!(found.ends_with("2 more matches; search with more specific keywords."));
    }

    #[test]
    fn search_says_when_nothing_matches() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &conversation(1));

        assert_eq!(
            search(root.path(), "zebra", None),
            "Nothing found in earlier sessions."
        );
    }

    #[test]
    fn search_says_which_keywords_it_left_out() {
        let root = tempfile::tempdir().unwrap();

        assert_eq!(
            search(root.path(), "a b c d e f g h i", None),
            "Nothing found in earlier sessions. Only the first 8 keywords were searched; search again with the rest."
        );
    }

    #[test]
    fn a_snippet_is_cut_around_the_match() {
        let text = format!("{} needle {}", "x".repeat(400), "y".repeat(400));

        let shown = snippet(&text, &["needle".into()]);

        assert!(shown.starts_with('…') && shown.ends_with('…'));
        assert!(shown.contains("needle"));
        assert_eq!(shown.chars().count(), SNIPPET_RADIUS * 2 + 2);
    }

    #[test]
    fn read_shows_the_turns_around_a_line() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &conversation(20));

        let shown = read(root.path(), "a", 11).unwrap();

        assert!(shown.starts_with(
            "Unnamed · /work/one · 2026-10-29T10:00:00.000Z\nsession a, turns 5–15 of 20"
        ));
        assert!(shown.contains("line 6 · 2026-10-29T10:00:00.000Z\nPerson: turn 5"));
        assert!(shown.contains("Person: turn 15"));
        assert!(!shown.contains("turn 4\n") && !shown.contains("turn 16"));
        assert!(
            shown.ends_with("Read again from the first or last line shown to page up or down.")
        );
    }

    #[test]
    fn read_pages_from_the_first_line_shown() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &conversation(20));

        let shown = read(root.path(), "a", 6).unwrap();

        assert!(shown.contains("session a, turns 1–10 of 20"));
    }

    #[test]
    fn read_shows_a_short_session_whole() {
        let root = tempfile::tempdir().unwrap();
        session(root.path(), "a", &conversation(3));

        let shown = read(root.path(), "a", 1).unwrap();

        assert!(shown.contains("turns 1–3 of 3"));
        assert!(!shown.contains("Read again"));
    }

    #[test]
    fn read_refuses_an_unknown_session() {
        let root = tempfile::tempdir().unwrap();

        assert_eq!(
            read(root.path(), "nope", 1).unwrap_err().to_string(),
            "no session nope; search_sessions gives the session_id of each hit"
        );
    }
}
