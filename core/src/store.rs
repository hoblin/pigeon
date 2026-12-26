use std::fs;
use std::io::{BufRead, BufReader, Split};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::Deserialize;

#[derive(Debug, PartialEq)]
pub struct Stored {
    pub id: String,
    pub cwd: PathBuf,
    pub name: Option<String>,
    pub started_at: String,
    pub active_at: String,
    pub path: PathBuf,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Header {
    Session {
        id: String,
        timestamp: String,
        cwd: PathBuf,
    },
    #[serde(other)]
    Other,
}

#[derive(Deserialize)]
struct Entry {
    #[serde(rename = "type")]
    kind: String,
    timestamp: Option<String>,
    name: Option<String>,
}

pub fn list(root: &Path) -> Vec<Stored> {
    session_files(root)
        .filter_map(|path| readable(&path))
        .collect()
}

pub fn find(root: &Path, id: &str) -> Option<Stored> {
    readable(&path(root, id)?)
}

pub fn path(root: &Path, id: &str) -> Option<PathBuf> {
    let suffix = format!("_{id}.jsonl");
    session_files(root)
        .filter(|path| path.to_string_lossy().ends_with(&suffix))
        .find(|path| {
            lines(path)
                .and_then(|mut lines| header(&mut lines))
                .is_ok_and(|(header, ..)| header == id)
        })
}

fn session_files(root: &Path) -> impl Iterator<Item = PathBuf> {
    files(root)
        .flat_map(|path| match path.is_dir() {
            true => files(&path).collect(),
            false => vec![path],
        })
        .filter(|path| {
            path.extension()
                .is_some_and(|extension| extension == "jsonl")
        })
}

fn readable(path: &Path) -> Option<Stored> {
    read(path)
        .inspect_err(|error| tracing::debug!("skipping {}: {error:#}", path.display()))
        .ok()
}

fn files(directory: &Path) -> impl Iterator<Item = PathBuf> {
    fs::read_dir(directory)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
}

fn lines(path: &Path) -> Result<Split<BufReader<fs::File>>> {
    Ok(BufReader::new(fs::File::open(path)?).split(b'\n'))
}

fn header(lines: &mut Split<BufReader<fs::File>>) -> Result<(String, String, PathBuf)> {
    let header = lines.next().context("empty file")??;
    let Header::Session { id, timestamp, cwd } = serde_json::from_slice(&header)? else {
        anyhow::bail!("the first line is not a session header");
    };
    Ok((id, timestamp, cwd))
}

fn read(path: &Path) -> Result<Stored> {
    let mut lines = lines(path)?;
    let (id, timestamp, cwd) = header(&mut lines)?;
    let mut name = None;
    let mut active_at = timestamp.clone();
    for line in lines {
        let Ok(entry) = serde_json::from_slice::<Entry>(&line?) else {
            continue;
        };
        match (entry.kind.as_str(), entry.timestamp) {
            ("session_info", _) => name = entry.name,
            ("message" | "custom_message", Some(timestamp)) => active_at = timestamp,
            _ => {}
        }
    }
    Ok(Stored {
        id,
        cwd,
        name,
        started_at: timestamp,
        active_at,
        path: path.to_path_buf(),
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub fn write_session(root: &Path, id: &str, cwd: &str, lines: &[&str]) -> PathBuf {
        let directory = root.join(format!(
            "--{}--",
            cwd.trim_start_matches('/').replace('/', "-")
        ));
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!("2026-10-29T10-00-00-000Z_{id}.jsonl"));
        let header = format!(
            r#"{{"type":"session","version":3,"id":"{id}","timestamp":"2026-10-29T10:00:00.000Z","cwd":"{cwd}"}}"#
        );
        let body = std::iter::once(header.as_str())
            .chain(lines.iter().copied())
            .collect::<Vec<_>>()
            .join("\n");
        fs::write(&path, body + "\n").unwrap();
        path
    }

    #[test]
    fn lists_every_session_with_its_header() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "a", "/work/one", &[]);

        assert_eq!(
            list(root.path()),
            vec![Stored {
                id: "a".into(),
                cwd: "/work/one".into(),
                name: None,
                started_at: "2026-10-29T10:00:00.000Z".into(),
                active_at: "2026-10-29T10:00:00.000Z".into(),
                path,
            }]
        );
    }

    #[test]
    fn lists_sessions_kept_flat_in_a_custom_session_dir() {
        let root = tempfile::tempdir().unwrap();
        let grouped = write_session(root.path(), "a", "/work/one", &[]);
        let flat = root.path().join(grouped.file_name().unwrap());
        fs::rename(&grouped, &flat).unwrap();
        write_session(root.path(), "b", "/work/two", &[]);

        let mut ids: Vec<_> = list(root.path())
            .into_iter()
            .map(|stored| stored.id)
            .collect();
        ids.sort();

        assert_eq!(ids, vec!["a", "b"]);
        assert_eq!(find(root.path(), "a").unwrap().path, flat);
    }

    #[test]
    fn the_latest_session_info_names_the_session() {
        let root = tempfile::tempdir().unwrap();
        write_session(
            root.path(),
            "a",
            "/work/one",
            &[
                r#"{"type":"session_info","id":"1","parentId":null,"timestamp":"t","name":"first"}"#,
                r#"{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{}}"#,
                r#"{"type":"session_info","id":"3","parentId":"2","timestamp":"t","name":"second"}"#,
            ],
        );

        assert_eq!(list(root.path())[0].name.as_deref(), Some("second"));
    }

    #[test]
    fn the_last_message_dates_the_latest_activity() {
        let root = tempfile::tempdir().unwrap();
        write_session(
            root.path(),
            "a",
            "/work/one",
            &[
                r#"{"type":"message","id":"1","parentId":null,"timestamp":"2026-10-29T10:05:00.000Z","message":{}}"#,
                r#"{"type":"custom_message","id":"2","parentId":"1","timestamp":"2026-10-29T10:09:00.000Z","content":"x","display":true}"#,
                r#"{"type":"usage","id":"3","parentId":"2","timestamp":"2026-10-29T10:20:00.000Z","kind":"cache_warm"}"#,
                r#"{"type":"session_info","id":"4","parentId":"3","timestamp":"2026-10-29T10:21:00.000Z","name":"named"}"#,
            ],
        );

        let stored = &list(root.path())[0];
        assert_eq!(stored.active_at, "2026-10-29T10:09:00.000Z");
        assert_eq!(stored.name.as_deref(), Some("named"));
    }

    #[test]
    fn a_session_with_no_messages_was_last_active_when_it_started() {
        let root = tempfile::tempdir().unwrap();
        write_session(
            root.path(),
            "a",
            "/work/one",
            &[
                r#"{"type":"model_change","id":"1","parentId":null,"timestamp":"2026-10-29T10:05:00.000Z","provider":"p","modelId":"m"}"#,
            ],
        );

        assert_eq!(list(root.path())[0].active_at, "2026-10-29T10:00:00.000Z");
    }

    #[test]
    fn skips_files_that_are_not_sessions() {
        let root = tempfile::tempdir().unwrap();
        write_session(root.path(), "a", "/work/one", &[]);
        let directory = root.path().join("--work-one--");
        fs::write(directory.join("broken.jsonl"), "not json\n").unwrap();
        fs::write(directory.join("empty.jsonl"), "").unwrap();
        fs::write(directory.join("notes.txt"), "hello\n").unwrap();

        let ids: Vec<_> = list(root.path())
            .into_iter()
            .map(|stored| stored.id)
            .collect();

        assert_eq!(ids, vec!["a"]);
    }

    #[test]
    fn a_missing_root_lists_nothing() {
        assert!(list(Path::new("/nonexistent/pigeon")).is_empty());
    }

    #[test]
    fn finds_a_session_by_id() {
        let root = tempfile::tempdir().unwrap();
        write_session(root.path(), "a", "/work/one", &[]);
        write_session(root.path(), "b", "/work/two", &[]);

        assert_eq!(
            find(root.path(), "b").unwrap().cwd,
            PathBuf::from("/work/two")
        );
        assert!(find(root.path(), "c").is_none());
    }
}
