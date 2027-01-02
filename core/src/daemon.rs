use std::cmp::Reverse;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use base64::prelude::*;
use serde_json::{Map, Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::net::unix::OwnedWriteHalf;
use tokio::sync::{Mutex, broadcast};

use crate::archive::Archive;
use crate::context;
use crate::images::{self, Limits};
use crate::live::Live;
use crate::names::Names;
use crate::peers;
use crate::pi::{Header, Launch, Pi, is_dialog};
use crate::protocol::{self, Command, Request, event, object};
use crate::recall;
use crate::store;
use crate::stt::Stt;

const EVENT_BACKLOG: usize = 1024;

type Known = (
    Vec<store::Stored>,
    HashMap<String, Arc<Pi>>,
    BTreeMap<String, String>,
);

pub struct Daemon {
    pi: PathBuf,
    session_dir: Option<PathBuf>,
    socket: PathBuf,
    trash: PathBuf,
    root: PathBuf,
    archive: Archive,
    names: Names,
    live: Arc<Mutex<HashMap<String, Arc<Pi>>>>,
    waits: std::sync::Mutex<HashSet<(String, String)>>,
    events: broadcast::Sender<Value>,
    stt: Stt,
}

impl Daemon {
    pub fn new(
        pi: PathBuf,
        session_dir: Option<PathBuf>,
        socket: PathBuf,
        trash: PathBuf,
        stt: Stt,
    ) -> Result<Self> {
        let session_dir = session_dir.map(std::path::absolute).transpose()?;
        let root = match &session_dir {
            Some(session_dir) => session_dir.clone(),
            None => home()?.join(".pi/agent/sessions"),
        };
        Ok(Self {
            pi,
            session_dir,
            socket: std::path::absolute(socket)?,
            trash,
            archive: Archive::open(&root)?,
            names: Names::open(&root)?,
            root,
            live: Default::default(),
            waits: Default::default(),
            events: broadcast::channel(EVENT_BACKLOG).0,
            stt,
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Value> {
        self.events.subscribe()
    }

    pub async fn handle(&self, request: Request) -> Value {
        let Request { id, command } = request;
        match self.dispatch(command).await {
            Ok(payload) => protocol::success(id, payload),
            Err(error) => protocol::failure(id, &format!("{error:#}")),
        }
    }

    async fn dispatch(&self, command: Command) -> Result<Map<String, Value>> {
        match command {
            Command::Hello => Ok(object(json!({"protocol": protocol::VERSION}))),
            Command::Sessions => self.sessions().await,
            Command::Start { cwd } => self.start(cwd).await,
            Command::Resume { session_id } => self.resume(session_id).await,
            Command::Prompt {
                session_id,
                text,
                images,
            } => self.send("prompt", &session_id, text, images).await,
            Command::Steer {
                session_id,
                text,
                images,
            } => self.send("steer", &session_id, text, images).await,
            Command::FollowUp {
                session_id,
                text,
                images,
            } => self.send("follow_up", &session_id, text, images).await,
            Command::Transcribe { audio } => {
                let audio = BASE64_STANDARD
                    .decode(audio)
                    .context("the audio is not base64")?;
                let text = self.stt.transcribe(audio).await?;
                Ok(object(json!({"text": text})))
            }
            Command::History { session_id } => {
                let mut history = self.history(&session_id).await?;
                history.values_mut().for_each(images::refer);
                Ok(history)
            }
            Command::Images { session_id, images } => {
                let messages = self.messages(&session_id).await?;
                Ok(object(json!({"images": images::pick(&messages, &images)})))
            }
            Command::Abort { session_id } => {
                abort(&*self.open(&session_id).await?).await?;
                Ok(Map::new())
            }
            Command::Close { session_id } => {
                self.close(&self.open(&session_id).await?).await?;
                Ok(Map::new())
            }
            Command::Archive { session_id } => self.put_away(&session_id).await,
            Command::Restore { session_id } => {
                self.archive.restore(&session_id)?;
                Ok(Map::new())
            }
            Command::Delete { session_id } => self.delete(&session_id).await,
            Command::Answer {
                session_id,
                dialog_id,
                answer,
            } => {
                self.open(&session_id)
                    .await?
                    .answer(&dialog_id, object(serde_json::to_value(answer)?))
                    .await?;
                Ok(Map::new())
            }
            Command::Models { session_id } => {
                relay(
                    self.wake(&session_id).await?,
                    json!({"type": "get_available_models"}),
                )
                .await
            }
            Command::SetModel {
                session_id,
                provider,
                model_id,
            } => {
                let model = self
                    .wake(&session_id)
                    .await?
                    .request(
                        json!({"type": "set_model", "provider": provider, "modelId": model_id}),
                    )
                    .await?;
                Ok(object(json!({"model": model})))
            }
            Command::ThinkingLevels { session_id } => {
                relay(
                    self.wake(&session_id).await?,
                    json!({"type": "get_available_thinking_levels"}),
                )
                .await
            }
            Command::SetThinkingLevel { session_id, level } => {
                relay(
                    self.wake(&session_id).await?,
                    json!({"type": "set_thinking_level", "level": level}),
                )
                .await
            }
            Command::Compact {
                session_id,
                instructions,
            } => {
                let mut command = json!({"type": "compact"});
                if let Some(instructions) = instructions {
                    command["customInstructions"] = instructions.into();
                }
                relay(self.wake(&session_id).await?, command).await
            }
            Command::Commands { session_id } => {
                relay(
                    self.open(&session_id).await?,
                    json!({"type": "get_commands"}),
                )
                .await
            }
            Command::Bash {
                session_id,
                command,
            } => {
                relay(
                    self.wake(&session_id).await?,
                    json!({"type": "bash", "command": command}),
                )
                .await
            }
            Command::AbortBash { session_id } => {
                relay(self.open(&session_id).await?, json!({"type": "abort_bash"})).await
            }
            Command::State { session_id } => {
                relay(self.open(&session_id).await?, json!({"type": "get_state"})).await
            }
            Command::Stats { session_id } => {
                relay(
                    self.open(&session_id).await?,
                    json!({"type": "get_session_stats"}),
                )
                .await
            }
        }
    }

    async fn send(
        &self,
        kind: &str,
        session_id: &str,
        text: String,
        images: Vec<String>,
    ) -> Result<Map<String, Value>> {
        let pi = self.wake(session_id).await?;
        let mut command = json!({"type": kind, "message": text});
        if images.is_empty() {
            return Ok(object(pi.request(command).await?));
        }
        let state = pi.request(json!({"type": "get_state"})).await?;
        let limits = Limits::of(&state["model"])?;
        let fitted = tokio::task::spawn_blocking(move || {
            images
                .iter()
                .map(|image| images::fit(image, &limits))
                .collect::<Result<Vec<_>>>()
        })
        .await??;
        let references: Vec<_> = fitted
            .iter()
            .map(|image| images::reference(image["data"].as_str().unwrap()))
            .collect();
        command["images"] = json!(fitted);
        let mut reply = object(pi.request(command).await?);
        reply.insert("images".into(), json!(references));
        Ok(reply)
    }

    async fn known(&self) -> Result<Known> {
        let root = self.root.clone();
        let stored = tokio::task::spawn_blocking(move || store::list(&root)).await?;
        let live = self.live.lock().await.clone();
        let names = self.names.of(stored
            .iter()
            .map(|session| (session.id.as_str(), session.cwd.as_path()))
            .chain(live.values().map(|pi| (pi.id.as_str(), pi.cwd.as_path()))))?;
        Ok((stored, live, names))
    }

    async fn sessions(&self) -> Result<Map<String, Value>> {
        let (stored, live, names) = self.known().await?;
        let archived = self.archive.ids();
        let mut directories: BTreeMap<PathBuf, Vec<Value>> = BTreeMap::new();
        let listing = |id: &str, name: Option<&str>, file: Option<&store::Stored>| {
            let pi = live.get(id);
            let (working, dialogs) = pi.map(|pi| pi.activity()).unwrap_or_default();
            json!({
                "id": id,
                "agent_name": names.get(id),
                "name": name,
                "started_at": file.map(|file| &file.started_at),
                "active_at": file.map(|file| &file.active_at),
                "live": pi.is_some(),
                "terminal": pi.is_some_and(|pi| pi.terminal()),
                "working": working,
                "dialogs": dialogs,
                "archived": archived.contains(id),
            })
        };
        for session in &stored {
            directories
                .entry(session.cwd.clone())
                .or_default()
                .push(listing(&session.id, session.name.as_deref(), Some(session)));
        }
        for pi in live.values() {
            if !stored.iter().any(|session| session.id == pi.id) {
                directories.entry(pi.cwd.clone()).or_default().push(listing(
                    &pi.id,
                    pi.name.as_deref(),
                    None,
                ));
            }
        }
        let directories: Vec<Value> = directories
            .into_iter()
            .map(|(cwd, mut sessions)| {
                sessions.sort_by(|a, b| newest_first(a).cmp(&newest_first(b)));
                json!({"cwd": cwd, "sessions": sessions})
            })
            .collect();
        Ok(object(json!({"directories": directories})))
    }

    async fn peers(self: &Arc<Self>, request: peers::Request) -> Result<String> {
        match request {
            peers::Request::List { from } => self.list(from.as_deref()).await,
            peers::Request::Send {
                from,
                session_name,
                message,
            } => self.message(&from, &session_name, &message).await,
            peers::Request::Start {
                from,
                cwd,
                message,
                model,
            } => self.start_for(&from, &cwd, message, model).await,
            peers::Request::Stop { session_name } => self.stop(&session_name).await,
            peers::Request::Close { session_name } => self.close_for(&session_name).await,
            peers::Request::Peek { session_name } => self.peek(&session_name).await,
            peers::Request::Wait { from, session_name } => self.wait(from, &session_name).await,
            peers::Request::Answer {
                session_name,
                answer,
                cancel,
            } => {
                self.answer_for(&session_name, answer.as_deref(), cancel)
                    .await
            }
        }
    }

    fn named(&self, name: &str) -> Result<(String, String)> {
        self.names
            .named(name)
            .filter(|(id, _)| !self.archive.contains(id))
            .with_context(|| format!("no session is named {name}; list_sessions gives the names"))
    }

    async fn cwd(&self, session_id: &str) -> Result<PathBuf> {
        match self.awake(session_id).await {
            Some(pi) => Ok(pi.cwd.clone()),
            None => Ok(self.stored(session_id).await?.cwd),
        }
    }

    fn name(&self, session_id: &str, cwd: &Path) -> Result<String> {
        Ok(self.names.of([(session_id, cwd)])?[session_id].clone())
    }

    async fn start_for(
        &self,
        from: &str,
        cwd: &Path,
        message: Option<String>,
        model: Option<String>,
    ) -> Result<String> {
        let here = self.cwd(from).await?;
        let sender = self.name(from, &here)?;
        let cwd = directory(&here, cwd).await?;
        let model = model
            .as_deref()
            .map(|model| {
                model
                    .split_once('/')
                    .with_context(|| format!("the model {model} is not provider/id"))
            })
            .transpose()?;
        let pi = self.spawn(cwd).await?;
        let name = self.name(&pi.id, &pi.cwd)?;
        let started = format!("Started {name}.");
        if let Some((provider, model_id)) = model {
            pi.request(json!({"type": "set_model", "provider": provider, "modelId": model_id}))
                .await
                .with_context(|| {
                    format!("{started} Its model stays as it was, and it has no message yet")
                })?;
        }
        let Some(message) = message else {
            return Ok(format!("{started} It waits for a message."));
        };
        follow_up(&pi, &peers::addressed(&sender, &message))
            .await
            .with_context(|| format!("{started} Your message did not reach it"))?;
        Ok(format!(
            "{started} It is on your message. {}",
            peers::writes_back(&name)
        ))
    }

    async fn stop(&self, name: &str) -> Result<String> {
        let (target, name) = self.named(name)?;
        let Some(pi) = self.awake(&target).await else {
            return Ok(format!("{name} is asleep; there is nothing to stop."));
        };
        abort(&pi).await?;
        Ok(format!("Stopped {name}. It waits for the next message."))
    }

    async fn close_for(&self, name: &str) -> Result<String> {
        let (target, name) = self.named(name)?;
        let Some(pi) = self.awake(&target).await else {
            return Ok(format!(
                "{name} is asleep already; there is nothing to close."
            ));
        };
        if pi.terminal() {
            bail!("{name} runs in a terminal; only its terminal closes it");
        }
        at_rest(&pi, &name)?;
        self.close(&pi).await?;
        Ok(format!(
            "Closed {name}. Any message wakes it, so send one only with new work."
        ))
    }

    async fn peek(&self, name: &str) -> Result<String> {
        let (target, name) = self.named(name)?;
        let pi = self.awake(&target).await;
        let stored = self.find(&target).await?;
        let (cwd, title, active_at) = match (&stored, &pi) {
            (Some(stored), _) => (
                stored.cwd.clone(),
                stored.name.clone(),
                Some(stored.active_at.as_str()),
            ),
            (None, Some(pi)) => (pi.cwd.clone(), pi.name.clone(), None),
            (None, None) => bail!("{name} has no session to show"),
        };
        let path = stored.as_ref().map(|stored| stored.path.clone());
        let (recent, messages) = tokio::task::spawn_blocking(move || match path {
            Some(path) => anyhow::Ok((peers::recent(&path), context::messages(&path)?)),
            None => Ok(Default::default()),
        })
        .await??;
        let recent = peers::Recent {
            asked: None,
            latest: None,
            ..recent
        };
        let shown = entry(name, pi.as_ref(), &cwd, title, active_at, recent);
        Ok(format!(
            "{}\n\n{}",
            peers::listed(&shown, jiff::Timestamp::now()),
            peers::turns(&messages)
        ))
    }

    async fn wait(self: &Arc<Self>, from: String, name: &str) -> Result<String> {
        let (target, name) = self.named(name)?;
        let mut events = self.events.subscribe();
        let Some(pi) = self.awake(&target).await else {
            return Ok(format!(
                "{name} is asleep: it does nothing until a message wakes it."
            ));
        };
        if let Some(standing) = self.standing(&pi, &name).await {
            return Ok(standing);
        }
        let waiting = format!(
            "Waiting. A notice wakes you once {name} goes idle, asks a question or is closed, so end your turn when nothing else is left to do."
        );
        let wait = (from.clone(), target.clone());
        if !self.waits.lock().unwrap().insert(wait.clone()) {
            return Ok(waiting);
        }
        let daemon = self.clone();
        tokio::spawn(async move {
            let outcome = loop {
                let Some(notice) = daemon.outcome(&mut events, &target, &name).await else {
                    break None;
                };
                if !daemon.held(&mut events, &from).await {
                    break Some(notice);
                }
                if let Some(notice) = daemon.standing_of(&target, &name).await {
                    break Some(notice);
                }
            };
            daemon.waits.lock().unwrap().remove(&wait);
            let Some(notice) = outcome else {
                return;
            };
            let told = match daemon.wake(&from).await {
                Ok(pi) => follow_up(&pi, &peers::notice(&notice)).await.map(drop),
                Err(error) => Err(error),
            };
            if let Err(error) = told {
                tracing::warn!("telling {from} that {name} changed: {error:#}");
            }
        });
        Ok(waiting)
    }

    async fn answer_for(&self, name: &str, answer: Option<&str>, cancel: bool) -> Result<String> {
        let (target, name) = self.named(name)?;
        let dialog = match self.awake(&target).await {
            Some(pi) => pi
                .peek(|live| live.dialogs.first().cloned())
                .map(|dialog| (pi, dialog)),
            None => None,
        };
        let (pi, dialog) = dialog.with_context(|| format!("{name} is not asking anything"))?;
        let response = peers::response(&dialog, answer, cancel)?;
        pi.answer(
            dialog["id"].as_str().unwrap_or_default(),
            object(serde_json::to_value(response)?),
        )
        .await?;
        Ok(format!("Answered {name}'s question; it carries on."))
    }

    async fn standing(&self, pi: &Pi, name: &str) -> Option<String> {
        match pi.peek(peers::state) {
            peers::State::Asking(question) => Some(peers::asking(name, &question)),
            peers::State::Working(..) => None,
            _ => Some(peers::settled(name, latest(&self.root, &pi.id).await)),
        }
    }

    async fn standing_of(&self, session_id: &str, name: &str) -> Option<String> {
        match self.awake(session_id).await {
            Some(pi) => self.standing(&pi, name).await,
            None => Some(peers::closed(name)),
        }
    }

    async fn working(&self, session_id: &str) -> bool {
        self.awake(session_id)
            .await
            .is_some_and(|pi| pi.peek(|live| live.working))
    }

    async fn held(&self, events: &mut broadcast::Receiver<Value>, session_id: &str) -> bool {
        if !self.working(session_id).await {
            return false;
        }
        loop {
            match events.recv().await {
                Err(broadcast::error::RecvError::Closed) => return true,
                Ok(event) if event["session_id"] != session_id => continue,
                _ if !self.working(session_id).await => return true,
                _ => continue,
            }
        }
    }

    async fn outcome(
        &self,
        events: &mut broadcast::Receiver<Value>,
        session_id: &str,
        name: &str,
    ) -> Option<String> {
        loop {
            let event = match events.recv().await {
                Ok(event) => event,
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    match self.standing_of(session_id, name).await {
                        Some(standing) => return Some(standing),
                        None => continue,
                    }
                }
                Err(broadcast::error::RecvError::Closed) => return None,
            };
            if event["session_id"] != session_id {
                continue;
            }
            if event["event"] == "closed" {
                return Some(peers::closed(name));
            }
            let record = &event["pi"];
            if record["type"] == "agent_settled" {
                return Some(peers::settled(name, latest(&self.root, session_id).await));
            }
            if is_dialog(record) {
                return Some(peers::asking(name, &peers::question(record)));
            }
        }
    }

    async fn list(&self, from: Option<&str>) -> Result<String> {
        let (stored, live, names) = self.known().await?;
        let archived = self.archive.ids();
        let stored: Vec<_> = stored
            .into_iter()
            .filter(|session| !archived.contains(&session.id))
            .collect();
        let paths: Vec<_> = stored
            .iter()
            .map(|session| (session.id.clone(), session.path.clone()))
            .collect();
        let mut recents: HashMap<String, peers::Recent> = tokio::task::spawn_blocking(move || {
            paths
                .into_iter()
                .map(|(id, path)| (id, peers::recent(&path)))
                .collect()
        })
        .await?;
        let mut entry = |id: &str, cwd: &Path, title: Option<String>, active_at: Option<&str>| {
            let recent = recents.remove(id).unwrap_or_default();
            let mut entry = entry(
                names[id].clone(),
                live.get(id),
                cwd,
                title,
                active_at,
                recent,
            );
            entry.you = from == Some(id);
            entry
        };
        let mut sessions: Vec<_> = stored
            .iter()
            .map(|session| {
                entry(
                    &session.id,
                    &session.cwd,
                    session.name.clone(),
                    Some(&session.active_at),
                )
            })
            .collect();
        for pi in live.values() {
            if !stored.iter().any(|session| session.id == pi.id) && !archived.contains(&pi.id) {
                sessions.push(entry(&pi.id, &pi.cwd, pi.name.clone(), None));
            }
        }
        sessions.sort_by_key(|session| (session.active_at.is_some(), Reverse(session.active_at)));
        Ok(peers::listing(&sessions, jiff::Timestamp::now()))
    }

    async fn message(&self, from: &str, to: &str, message: &str) -> Result<String> {
        let (target, to) = self.named(to)?;
        let sender = self.name(from, &self.cwd(from).await?)?;
        let woken = self.awake(&target).await.is_none();
        let pi = self.wake(&target).await?;
        let reply = follow_up(&pi, &peers::addressed(&sender, message)).await?;
        Ok(peers::delivered(&to, woken, &reply["disposition"]))
    }

    async fn start(&self, cwd: PathBuf) -> Result<Map<String, Value>> {
        let cwd = directory(&home()?, &cwd).await?;
        Ok(object(
            json!({"session": described(&*self.spawn(cwd).await?)}),
        ))
    }

    async fn spawn(&self, cwd: PathBuf) -> Result<Arc<Pi>> {
        let id = uuid::Uuid::now_v7().to_string();
        let mut live = self.live.lock().await;
        self.launch(
            &mut live,
            Launch {
                binary: &self.pi,
                session_dir: self.session_dir.as_deref(),
                socket: &self.socket,
                cwd: &cwd,
                id: &id,
                name: None,
                resume: None,
            },
        )
    }

    async fn resume(&self, session_id: String) -> Result<Map<String, Value>> {
        let stored = self.find(&session_id).await?;
        let session = match self.awake(&session_id).await {
            Some(pi) => {
                let mut session = described(unless_closing(&pi)?.as_ref());
                if let Some(stored) = stored {
                    session["name"] = json!(stored.name);
                }
                session
            }
            None => {
                let stored = stored.with_context(|| format!("no stored session {session_id}"))?;
                json!({"id": stored.id, "cwd": stored.cwd, "name": stored.name, "live": false, "terminal": false})
            }
        };
        Ok(object(json!({"session": session})))
    }

    async fn wake(&self, session_id: &str) -> Result<Arc<Pi>> {
        if let Some(pi) = self.awake(session_id).await {
            return unless_closing(&pi);
        }
        let stored = self.stored(session_id).await?;
        let mut live = self.live.lock().await;
        if let Some(pi) = live.get(session_id) {
            return unless_closing(pi);
        }
        self.launch(
            &mut live,
            Launch {
                binary: &self.pi,
                session_dir: self.session_dir.as_deref(),
                socket: &self.socket,
                cwd: &stored.cwd,
                id: &stored.id,
                name: stored.name.clone(),
                resume: Some(&stored.path),
            },
        )
    }

    async fn history(&self, session_id: &str) -> Result<Map<String, Value>> {
        let Some(pi) = self.awake(session_id).await else {
            let messages = self.stored_messages(session_id).await?;
            let mut history =
                object(json!({"messages": messages, "streaming": false, "compacting": false}));
            history.extend(Live::default().snapshot());
            return Ok(history);
        };
        let live = pi.live();
        let state = pi.request(json!({"type": "get_state"})).await?;
        let mut history = object(pi.request(json!({"type": "get_messages"})).await?);
        history.insert("streaming".into(), state["isStreaming"].clone());
        history.insert("compacting".into(), state["isCompacting"].clone());
        history.extend(live);
        Ok(history)
    }

    async fn messages(&self, session_id: &str) -> Result<Value> {
        match self.awake(session_id).await {
            Some(pi) => Ok(pi.request(json!({"type": "get_messages"})).await?["messages"].take()),
            None => Ok(self.stored_messages(session_id).await?.into()),
        }
    }

    async fn stored_messages(&self, session_id: &str) -> Result<Vec<Value>> {
        let root = self.root.clone();
        let id = session_id.to_string();
        tokio::task::spawn_blocking(move || {
            let path =
                store::path(&root, &id).with_context(|| format!("no stored session {id}"))?;
            context::messages(&path)
        })
        .await?
    }

    async fn find(&self, session_id: &str) -> Result<Option<store::Stored>> {
        let root = self.root.clone();
        let id = session_id.to_string();
        Ok(tokio::task::spawn_blocking(move || store::find(&root, &id)).await?)
    }

    async fn stored(&self, session_id: &str) -> Result<store::Stored> {
        self.find(session_id)
            .await?
            .with_context(|| format!("no stored session {session_id}"))
    }

    async fn close(&self, pi: &Arc<Pi>) -> Result<()> {
        pi.close().await?;
        forget(&mut *self.live.lock().await, pi, &self.events);
        Ok(())
    }

    async fn put_away(&self, session_id: &str) -> Result<Map<String, Value>> {
        let pi = self.live.lock().await.get(session_id).cloned();
        if let Some(pi) = pi {
            at_rest(&pi, &format!("session {session_id}"))?;
            self.close(&pi).await?;
        }
        self.archive.archive(session_id)?;
        Ok(Map::new())
    }

    async fn delete(&self, session_id: &str) -> Result<Map<String, Value>> {
        if !self.archive.contains(session_id) {
            bail!("session {session_id} is not archived");
        }
        let pi = self.live.lock().await.get(session_id).cloned();
        if let Some(pi) = pi {
            self.close(&pi).await?;
        }
        let root = self.root.clone();
        let id = session_id.to_string();
        if let Some(path) = tokio::task::spawn_blocking(move || store::path(&root, &id)).await? {
            trash(&self.trash, &path).await?;
        }
        self.names.forget(session_id)?;
        self.archive.restore(session_id)?;
        Ok(Map::new())
    }

    pub async fn attach(self: &Arc<Self>, stream: UnixStream) -> Result<()> {
        let (input, output) = stream.into_split();
        let mut lines = BufReader::new(input).lines();
        let line = lines
            .next_line()
            .await?
            .context("the terminal sent no session header")?;
        if let Ok(request) = serde_json::from_str::<recall::Request>(&line) {
            let root = self.root.clone();
            let answer =
                tokio::task::spawn_blocking(move || recall::answer(&root, request)).await?;
            return reply(output, answer).await;
        }
        if let Ok(request) = serde_json::from_str::<peers::Request>(&line) {
            return reply(output, self.peers(request).await).await;
        }
        let header: Header = serde_json::from_str(&line)
            .with_context(|| format!("the terminal sent {line} instead of a session header"))?;
        let mut live = self.live.lock().await;
        let replaced = live.get(&header.id).cloned();
        if let Some(replaced) = &replaced {
            replaced.retire();
            forget(&mut live, replaced, &self.events);
        }
        let attached = Pi::attach(header, lines, output, self.events.clone());
        self.register(&mut live, attached);
        drop(live);
        if let Some(replaced) = replaced
            && !replaced.terminal()
        {
            replaced.close().await?;
        }
        Ok(())
    }

    fn launch(&self, live: &mut HashMap<String, Arc<Pi>>, launch: Launch) -> Result<Arc<Pi>> {
        let spawned = Pi::spawn(launch, self.events.clone())?;
        Ok(self.register(live, spawned))
    }

    fn register(
        &self,
        live: &mut HashMap<String, Arc<Pi>>,
        (pi, reader): (Arc<Pi>, tokio::task::JoinHandle<()>),
    ) -> Arc<Pi> {
        live.insert(pi.id.clone(), pi.clone());
        let registry = self.live.clone();
        let events = self.events.clone();
        let exited = pi.clone();
        tokio::spawn(async move {
            reader.await.ok();
            forget(&mut *registry.lock().await, &exited, &events);
        });
        pi
    }

    async fn awake(&self, session_id: &str) -> Option<Arc<Pi>> {
        self.live.lock().await.get(session_id).cloned()
    }

    async fn open(&self, session_id: &str) -> Result<Arc<Pi>> {
        self.awake(session_id)
            .await
            .with_context(|| format!("session {session_id} is not open"))
    }
}

fn home() -> Result<PathBuf> {
    dirs::home_dir().context("no home directory")
}

async fn directory(base: &Path, cwd: &Path) -> Result<PathBuf> {
    let path = match cwd.strip_prefix("~") {
        Ok(rest) => home()?.join(rest),
        Err(_) => base.join(cwd),
    };
    tokio::fs::canonicalize(path)
        .await
        .with_context(|| format!("no directory {}", cwd.display()))
}

async fn reply(mut output: OwnedWriteHalf, answer: Result<String>) -> Result<()> {
    let reply = match answer {
        Ok(text) => json!({"text": text}),
        Err(error) => json!({"error": format!("{error:#}")}),
    };
    output.write_all(format!("{reply}\n").as_bytes()).await?;
    Ok(())
}

async fn relay(pi: Arc<Pi>, command: Value) -> Result<Map<String, Value>> {
    Ok(object(pi.request(command).await?))
}

async fn abort(pi: &Pi) -> Result<()> {
    pi.cancel_dialogs().await;
    pi.request(json!({"type": "abort"})).await?;
    Ok(())
}

async fn follow_up(pi: &Pi, message: &str) -> Result<Value> {
    pi.request(json!({"type": "prompt", "message": message, "streamingBehavior": "followUp"}))
        .await
}

fn at_rest(pi: &Pi, who: &str) -> Result<()> {
    match pi.activity() {
        (_, dialogs) if !dialogs.is_empty() => {
            bail!("{who} is asking a question; finish or stop it first")
        }
        (true, _) => bail!("{who} is working; finish or stop it first"),
        _ => Ok(()),
    }
}

fn entry(
    agent_name: String,
    pi: Option<&Arc<Pi>>,
    cwd: &Path,
    title: Option<String>,
    active_at: Option<&str>,
    recent: peers::Recent,
) -> peers::Listed {
    peers::Listed {
        agent_name,
        you: false,
        title,
        cwd: cwd.to_path_buf(),
        terminal: pi.is_some_and(|pi| pi.terminal()),
        state: pi.map_or(peers::State::Asleep, |pi| pi.peek(peers::state)),
        active_at: active_at.and_then(|at| at.parse().ok()),
        recent,
    }
}

async fn latest(root: &Path, session_id: &str) -> Option<String> {
    let (root, id) = (root.to_path_buf(), session_id.to_string());
    tokio::task::spawn_blocking(move || peers::recent(&store::path(&root, &id)?).latest)
        .await
        .ok()?
}

fn unless_closing(pi: &Arc<Pi>) -> Result<Arc<Pi>> {
    if pi.is_closing() {
        bail!("session {} is closing", pi.id);
    }
    Ok(pi.clone())
}

fn forget(live: &mut HashMap<String, Arc<Pi>>, pi: &Arc<Pi>, events: &broadcast::Sender<Value>) {
    if live
        .get(&pi.id)
        .is_some_and(|current| Arc::ptr_eq(current, pi))
    {
        live.remove(&pi.id);
        events
            .send(event("closed", object(json!({"session_id": pi.id}))))
            .ok();
    }
}

async fn trash(binary: &Path, path: &Path) -> Result<()> {
    let output = tokio::process::Command::new(binary)
        .arg(path)
        .output()
        .await
        .with_context(|| format!("running {}", binary.display()))?;
    if !output.status.success() {
        bail!(
            "{} {}: {}",
            binary.display(),
            path.display(),
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    Ok(())
}

fn newest_first(session: &Value) -> (bool, Reverse<Option<&str>>) {
    let started_at = session["started_at"].as_str();
    (started_at.is_some(), Reverse(started_at))
}

fn described(pi: &Pi) -> Value {
    json!({"id": pi.id, "cwd": pi.cwd, "name": pi.name, "live": true, "terminal": pi.terminal()})
}

#[cfg(test)]
pub(crate) mod tests {
    use std::time::Duration;

    use super::*;
    use crate::images::tests::png;
    use crate::store::tests::write_session;
    use crate::stt::tests::{speech, transcription_server, unreachable};

    pub fn stand_in() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("stand-in/pi")
    }

    pub fn trash() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("stand-in/trash")
    }

    pub fn request(text: &str) -> Request {
        Request::parse(text).unwrap()
    }

    pub async fn next_event(
        events: &mut broadcast::Receiver<Value>,
        wanted: impl Fn(&Value) -> bool,
    ) -> Value {
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let event = events.recv().await.unwrap();
                if wanted(&event) {
                    return event;
                }
            }
        })
        .await
        .expect("the event never came")
    }

    async fn until(condition: impl Fn() -> bool) {
        tokio::time::timeout(Duration::from_secs(10), async {
            while !condition() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("the condition never held");
    }

    fn pi_event(kind: &'static str) -> impl Fn(&Value) -> bool {
        move |event| event["pi"]["type"] == kind
    }

    struct Fixture {
        daemon: Arc<Daemon>,
        sessions: tempfile::TempDir,
        project: tempfile::TempDir,
    }

    fn fixture() -> Fixture {
        let sessions = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let daemon = Daemon::new(
            stand_in(),
            Some(sessions.path().into()),
            sessions.path().join("pigeon.sock"),
            trash(),
            unreachable(),
        )
        .unwrap();
        Fixture {
            daemon: Arc::new(daemon),
            sessions,
            project,
        }
    }

    impl Fixture {
        async fn start(&self) -> String {
            let cwd = self.project.path().display();
            let reply = self
                .daemon
                .handle(request(&format!(
                    r#"{{"id":1,"cmd":"start","cwd":"{cwd}"}}"#
                )))
                .await;
            assert_eq!(reply["ok"], true, "{reply}");
            reply["session"]["id"].as_str().unwrap().to_string()
        }

        async fn ask(&self, text: &str) -> Value {
            self.daemon.handle(request(text)).await
        }

        fn release(&self) {
            std::fs::write(self.project.path().join("released"), "").unwrap();
        }

        async fn terminal(&self, id: &str) -> (tokio::process::Child, Result<()>) {
            let dir = tempfile::tempdir().unwrap();
            let socket = dir.path().join("pigeon.sock");
            let listener = tokio::net::UnixListener::bind(&socket).unwrap();
            let terminal = tokio::process::Command::new(stand_in())
                .arg("--bridge")
                .arg(&socket)
                .args(["--session-id", id])
                .current_dir(self.project.path())
                .env("PI_CODING_AGENT_SESSION_DIR", self.sessions.path())
                .kill_on_drop(true)
                .spawn()
                .unwrap();
            let (stream, _) = listener.accept().await.unwrap();
            (terminal, self.daemon.attach(stream).await)
        }
    }

    #[tokio::test]
    async fn starts_a_session_in_a_directory() {
        let fixture = fixture();
        let cwd = fixture.project.path().display().to_string();

        let reply = fixture
            .ask(&format!(r#"{{"id":1,"cmd":"start","cwd":"{cwd}"}}"#))
            .await;

        assert_eq!(reply["ok"], true);
        assert_eq!(reply["session"]["cwd"], cwd);
        assert_eq!(reply["session"]["live"], true);
        assert!(uuid::Uuid::parse_str(reply["session"]["id"].as_str().unwrap()).is_ok());
    }

    #[test]
    fn a_relative_session_dir_means_the_same_place_to_pigeond_and_to_pi() {
        let daemon = Daemon::new(
            stand_in(),
            Some("sessions".into()),
            "pigeon.sock".into(),
            trash(),
            unreachable(),
        )
        .unwrap();

        let expected = std::env::current_dir().unwrap().join("sessions");
        assert_eq!(daemon.root, expected);
        assert_eq!(daemon.session_dir, Some(expected));
    }

    #[tokio::test]
    async fn starting_in_a_missing_directory_says_the_directory_is_missing() {
        let fixture = fixture();

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"start","cwd":"/nonexistent/pigeon"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .starts_with("no directory /nonexistent/pigeon: "),
            "{reply}"
        );
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn a_tilde_starts_a_session_in_the_home_folder() {
        let fixture = fixture();

        let reply = fixture.ask(r#"{"id":1,"cmd":"start","cwd":"~"}"#).await;

        let home = std::fs::canonicalize(dirs::home_dir().unwrap()).unwrap();
        assert_eq!(
            reply["session"]["cwd"],
            home.display().to_string(),
            "{reply}"
        );
    }

    #[tokio::test]
    async fn a_folder_under_home_given_with_a_tilde_starts_a_session_there() {
        let fixture = fixture();
        let folder = tempfile::tempdir_in(dirs::home_dir().unwrap()).unwrap();
        let name = folder.path().file_name().unwrap().to_str().unwrap();

        let reply = fixture
            .ask(&format!(r#"{{"id":1,"cmd":"start","cwd":"~/{name}"}}"#))
            .await;

        let expected = std::fs::canonicalize(folder.path()).unwrap();
        assert_eq!(
            reply["session"]["cwd"],
            expected.display().to_string(),
            "{reply}"
        );
    }

    #[tokio::test]
    async fn a_prompt_streams_pi_events_until_pi_settles() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"hello"}}"#
            ))
            .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;

        assert_eq!(
            reply,
            json!({"id": 2, "ok": true, "disposition": "started"})
        );
        assert_eq!(delta["event"], "pi");
        assert_eq!(delta["session_id"], id);
        assert_eq!(delta["pi"]["assistantMessageEvent"]["delta"], "echo: hello");
        assert_eq!(settled["pi"]["aborted"], false);
    }

    #[tokio::test]
    async fn a_pi_child_reaches_back_to_this_pigeond_on_its_socket() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"which socket"}}"#
            ))
            .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        let socket = fixture.sessions.path().join("pigeon.sock");
        assert_eq!(
            delta["pi"]["assistantMessageEvent"]["delta"],
            format!("echo: {}", socket.display())
        );
    }

    #[tokio::test]
    async fn a_prompt_reaches_pi_with_its_images() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        let image = png(40, 20);

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"look","images":["{image}"]}}"#
            ))
            .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        assert_eq!(reply["ok"], true, "{reply}");
        assert_eq!(
            delta["pi"]["assistantMessageEvent"]["delta"],
            "echo: look [image/png]"
        );
    }

    #[tokio::test]
    async fn a_prompt_answers_and_history_and_events_carry_its_images_by_reference() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        let image = png(3000, 1500);

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"look","images":["{image}"]}}"#
            ))
            .await;
        let sent = next_event(&mut events, pi_event("message_end")).await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let history = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        let block = json!({"type": "image", "image": reply["images"][0], "mimeType": "image/jpeg"});
        assert_ne!(reply["images"][0], images::reference(&image));
        assert_eq!(sent["pi"]["message"]["content"][1], block);
        assert_eq!(history["messages"][0]["content"][1], block);
    }

    #[tokio::test]
    async fn images_answers_the_wanted_images_the_session_holds() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        let image = png(40, 20);
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"look","images":["{image}"]}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"images","session_id":"{id}","images":["{}","nope"]}}"#,
                images::reference(&image)
            ))
            .await;

        assert_eq!(
            reply,
            json!({"id": 3, "ok": true, "images": {
                images::reference(&image): {"data": image, "mimeType": "image/png"},
            }})
        );
    }

    #[tokio::test]
    async fn a_prompt_with_an_image_the_model_cannot_take_is_refused() {
        let fixture = fixture();
        let id = fixture.start().await;
        let image = png(40, 20);
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"text only"}}"#
            ))
            .await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"prompt","session_id":"{id}","text":"look","images":["{image}"]}}"#
            ))
            .await;

        assert_eq!(reply["ok"], false);
        assert_eq!(reply["error"], "stand-in-text does not take images");
    }

    #[tokio::test]
    async fn a_steer_and_a_follow_up_queue_with_their_images_while_pi_works() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        let image = png(40, 20);
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let steer = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"steer","session_id":"{id}","text":"this","images":["{image}"]}}"#
            ))
            .await;
        let follow_up = fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"follow_up","session_id":"{id}","text":"then this","images":["{image}"]}}"#
            ))
            .await;
        next_event(&mut events, pi_event("queue_update")).await;
        let queue = next_event(&mut events, pi_event("queue_update")).await;

        let images = json!([images::reference(&image)]);
        assert_eq!(
            steer,
            json!({"id": 3, "ok": true, "disposition": "queued", "images": images})
        );
        assert_eq!(
            follow_up,
            json!({"id": 4, "ok": true, "disposition": "queued", "images": images})
        );
        assert_eq!(queue["pi"]["steering"], json!(["this [image/png]"]));
        assert_eq!(queue["pi"]["followUp"], json!(["then this [image/png]"]));
    }

    #[tokio::test]
    async fn a_recording_that_is_not_base64_is_refused() {
        let fixture = fixture();

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"transcribe","audio":"not base64!"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .starts_with("the audio is not base64")
        );
    }

    #[tokio::test]
    async fn a_recording_comes_back_as_its_transcript() {
        let server = transcription_server("whisper-1", "hello pigeon").await;
        let sessions = tempfile::tempdir().unwrap();
        let stt = Stt::remote(
            format!("{}/v1/audio/transcriptions", server.uri()),
            "whisper-1".into(),
            None,
            vec![],
        );
        let daemon = Daemon::new(
            stand_in(),
            Some(sessions.path().into()),
            sessions.path().join("pigeon.sock"),
            trash(),
            stt,
        )
        .unwrap();
        let audio = BASE64_STANDARD.encode(speech());

        let reply = daemon
            .handle(request(&format!(
                r#"{{"id":1,"cmd":"transcribe","audio":"{audio}"}}"#
            )))
            .await;

        assert_eq!(reply, json!({"id": 1, "ok": true, "text": "hello pigeon"}));
    }

    #[tokio::test]
    async fn history_returns_the_conversation_so_far() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"hello"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        let messages = reply["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0]["role"], "user");
        assert_eq!(messages[1]["content"][0]["text"], "echo: hello");
        assert_eq!(reply["streaming"], false);
        assert_eq!(reply["compacting"], false);
    }

    #[tokio::test]
    async fn history_tells_whether_pi_is_still_running() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply["streaming"], true);
        assert_eq!(reply["messages"][0]["content"][0]["text"], "wait");
    }

    #[tokio::test]
    async fn abort_stops_a_running_prompt() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let reply = fixture
            .ask(&format!(r#"{{"id":3,"cmd":"abort","session_id":"{id}"}}"#))
            .await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;

        assert_eq!(reply, json!({"id": 3, "ok": true}));
        assert_eq!(settled["pi"]["aborted"], true);
    }

    async fn dialog(
        fixture: &Fixture,
        events: &mut broadcast::Receiver<Value>,
        prompt: &str,
    ) -> (String, String) {
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"{prompt}"}}"#
            ))
            .await;
        let dialog = next_event(events, |event| {
            event["pi"]["type"] == "extension_ui_request" && event["pi"]["method"] != "notify"
        })
        .await;
        (id, dialog["pi"]["id"].as_str().unwrap().to_string())
    }

    fn reply_text(event: &Value) -> &Value {
        &event["pi"]["assistantMessageEvent"]["delta"]
    }

    #[tokio::test]
    async fn a_dialog_pi_asks_waits_for_the_answer_from_the_phone() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","value":"b"}}"#
            ))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "dialog_closed").await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        assert_eq!(reply, json!({"id": 3, "ok": true}));
        assert_eq!(
            closed,
            json!({"event": "dialog_closed", "session_id": id, "dialog_id": dialog})
        );
        assert_eq!(reply_text(&delta), "echo: b");
    }

    #[tokio::test]
    async fn a_confirm_dialog_is_answered_with_confirmed() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask confirm").await;

        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","confirmed":false}}"#
            ))
            .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        assert_eq!(reply_text(&delta), "echo: confirmed false");
    }

    #[tokio::test]
    async fn a_dialog_the_phone_cancels_lets_the_run_go_on() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;

        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","cancelled":true}}"#
            ))
            .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        assert_eq!(reply_text(&delta), "echo: cancelled");
    }

    #[tokio::test]
    async fn a_dialog_answered_already_is_refused() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;
        let answer = format!(
            r#"{{"id":3,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","value":"a"}}"#
        );
        fixture.ask(&answer).await;

        let again = fixture.ask(&answer).await;

        assert_eq!(again["ok"], false);
        assert_eq!(again["error"], format!("no open dialog {dialog}"));
    }

    #[tokio::test]
    async fn history_lists_the_dialogs_still_waiting_for_an_answer() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;
        let history = format!(r#"{{"id":4,"cmd":"history","session_id":"{id}"}}"#);

        let waiting = fixture.ask(&history).await;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","value":"a"}}"#
            ))
            .await;
        let answered = fixture.ask(&history).await;

        assert_eq!(waiting["dialogs"][0]["id"], dialog);
        assert_eq!(waiting["dialogs"][0]["options"], json!(["a", "b"]));
        assert_eq!(answered["dialogs"], json!([]));
    }

    #[tokio::test]
    async fn abort_cancels_the_dialogs_pi_is_waiting_on() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;

        let reply = fixture
            .ask(&format!(r#"{{"id":3,"cmd":"abort","session_id":"{id}"}}"#))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "dialog_closed").await;
        let delta = next_event(&mut events, pi_event("message_update")).await;
        let history = fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply, json!({"id": 3, "ok": true}));
        assert_eq!(closed["dialog_id"], dialog);
        assert_eq!(reply_text(&delta), "echo: cancelled");
        assert_eq!(history["dialogs"], json!([]));
    }

    #[tokio::test]
    async fn models_lists_what_pi_can_switch_to() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(r#"{{"id":2,"cmd":"models","session_id":"{id}"}}"#))
            .await;

        let ids: Vec<_> = reply["models"]
            .as_array()
            .unwrap()
            .iter()
            .map(|model| model["id"].clone())
            .collect();
        assert_eq!(ids, vec![json!("stand-in"), json!("stand-in-text")]);
    }

    #[tokio::test]
    async fn set_model_switches_pi_to_the_chosen_model() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"set_model","session_id":"{id}","provider":"stand-in","model_id":"stand-in-text"}}"#
            ))
            .await;
        let state = fixture
            .ask(&format!(r#"{{"id":3,"cmd":"state","session_id":"{id}"}}"#))
            .await;

        assert_eq!(reply["id"], 2);
        assert_eq!(reply["model"]["id"], "stand-in-text");
        assert_eq!(state["model"]["id"], "stand-in-text");
    }

    #[tokio::test]
    async fn set_model_to_a_model_pi_lacks_is_refused() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"set_model","session_id":"{id}","provider":"nowhere","model_id":"ghost"}}"#
            ))
            .await;

        assert_eq!(reply["ok"], false);
        assert_eq!(reply["error"], "Model not found: nowhere/ghost");
    }

    #[tokio::test]
    async fn thinking_levels_lists_the_levels_and_set_thinking_level_changes_it() {
        let fixture = fixture();
        let id = fixture.start().await;

        let levels = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"thinking_levels","session_id":"{id}"}}"#
            ))
            .await;
        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"set_thinking_level","session_id":"{id}","level":"high"}}"#
            ))
            .await;
        let state = fixture
            .ask(&format!(r#"{{"id":4,"cmd":"state","session_id":"{id}"}}"#))
            .await;

        assert_eq!(levels["levels"], json!(["off", "low", "high"]));
        assert_eq!(reply, json!({"id": 3, "ok": true}));
        assert_eq!(state["thinkingLevel"], "high");
    }

    #[tokio::test]
    async fn compact_hands_pi_the_instructions_and_returns_its_summary() {
        let fixture = fixture();
        let id = fixture.start().await;

        let focused = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"compact","session_id":"{id}","instructions":"keep the tests"}}"#
            ))
            .await;
        let plain = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"compact","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(focused["summary"], "compacted: keep the tests");
        assert_eq!(plain["summary"], "compacted");
    }

    #[tokio::test]
    async fn commands_lists_the_skills_prompts_and_extension_commands() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"commands","session_id":"{id}"}}"#
            ))
            .await;

        let sources: Vec<_> = reply["commands"]
            .as_array()
            .unwrap()
            .iter()
            .map(|command| (command["name"].clone(), command["source"].clone()))
            .collect();
        assert_eq!(
            sources,
            vec![
                (json!("skill:review"), json!("skill")),
                (json!("fix-tests"), json!("prompt")),
                (json!("gate"), json!("extension")),
            ]
        );
    }

    #[tokio::test]
    async fn bash_runs_a_command_in_the_session_and_streams_its_output() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"bash","session_id":"{id}","command":"pwd; exit 3"}}"#
            ))
            .await;
        let update = next_event(&mut events, pi_event("bash_execution_update")).await;

        let cwd = fixture.project.path().display().to_string();
        assert_eq!(reply["output"], format!("{cwd}\n"));
        assert_eq!(reply["exitCode"], 3);
        assert_eq!(update["pi"]["delta"], format!("{cwd}\n"));
    }

    #[tokio::test]
    async fn abort_bash_reaches_pi() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"abort_bash","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply, json!({"id": 2, "ok": true}));
    }

    #[tokio::test]
    async fn stats_report_what_the_session_costs_and_how_full_its_context_is() {
        let fixture = fixture();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(r#"{{"id":2,"cmd":"stats","session_id":"{id}"}}"#))
            .await;

        assert_eq!(reply["sessionId"], id);
        assert_eq!(reply["cost"], 0.25);
        assert_eq!(reply["contextUsage"]["percent"], 30);
    }

    #[tokio::test]
    async fn close_ends_the_session_and_announces_it() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        let reply = fixture
            .ask(&format!(r#"{{"id":2,"cmd":"close","session_id":"{id}"}}"#))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;
        let prompt = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"prompt","session_id":"{id}","text":"hi"}}"#
            ))
            .await;

        assert_eq!(reply, json!({"id": 2, "ok": true}));
        assert_eq!(closed, json!({"event": "closed", "session_id": id}));
        assert_eq!(prompt["ok"], false);
        assert!(
            prompt["error"]
                .as_str()
                .unwrap()
                .contains("no stored session")
        );
    }

    #[tokio::test]
    async fn sessions_are_grouped_by_directory_with_names_and_liveness() {
        let fixture = fixture();
        let root = fixture.sessions.path();
        write_session(
            root,
            "old",
            "/work/one",
            &[
                r#"{"type":"session_info","id":"1","parentId":null,"timestamp":"t","name":"Refactor"}"#,
            ],
        );
        write_session(root, "other", "/work/two", &[]);
        let id = fixture.start().await;

        let reply = fixture.ask(r#"{"id":2,"cmd":"sessions"}"#).await;

        let cwd = fixture.project.path().display().to_string();
        let directories = reply["directories"].as_array().unwrap();
        let cwds: Vec<_> = directories.iter().map(|d| d["cwd"].clone()).collect();
        let mut expected = vec![json!(cwd), json!("/work/one"), json!("/work/two")];
        expected.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
        assert_eq!(cwds, expected);
        let session = |cwd: &str| {
            directories.iter().find(|d| d["cwd"] == cwd).unwrap()["sessions"][0].clone()
        };
        assert_eq!(session("/work/one")["name"], "Refactor");
        assert_eq!(session("/work/one")["live"], false);
        assert_eq!(session(&cwd)["id"], id);
        assert_eq!(session(&cwd)["live"], true);
    }

    #[tokio::test]
    async fn sessions_list_a_session_as_working_until_pi_settles() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let running = fixture.ask(r#"{"id":3,"cmd":"sessions"}"#).await;
        fixture
            .ask(&format!(r#"{{"id":4,"cmd":"abort","session_id":"{id}"}}"#))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let settled = fixture.ask(r#"{"id":5,"cmd":"sessions"}"#).await;

        assert_eq!(running["directories"][0]["sessions"][0]["working"], true);
        assert_eq!(settled["directories"][0]["sessions"][0]["working"], false);
    }

    #[tokio::test]
    async fn sessions_list_the_dialogs_a_session_waits_on() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, dialog) = dialog(&fixture, &mut events, "ask").await;

        let waiting = fixture.ask(r#"{"id":3,"cmd":"sessions"}"#).await;
        fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"answer","session_id":"{id}","dialog_id":"{dialog}","value":"a"}}"#
            ))
            .await;
        let answered = fixture.ask(r#"{"id":5,"cmd":"sessions"}"#).await;

        assert_eq!(
            waiting["directories"][0]["sessions"][0]["dialogs"],
            json!([dialog])
        );
        assert_eq!(
            answered["directories"][0]["sessions"][0]["dialogs"],
            json!([])
        );
    }

    #[tokio::test]
    async fn a_new_session_pi_has_not_stored_yet_is_listed_first() {
        let fixture = fixture();
        let cwd = fixture.project.path().display().to_string();
        write_session(fixture.sessions.path(), "stored", &cwd, &[]);
        let id = fixture.start().await;

        let reply = fixture.ask(r#"{"id":2,"cmd":"sessions"}"#).await;

        let names = fixture.daemon.names.of([]).unwrap();
        assert_eq!(
            reply["directories"][0]["sessions"],
            json!([
                {"id": id, "agent_name": names[&id], "name": null, "started_at": null, "active_at": null, "live": true, "terminal": false, "working": false, "dialogs": [], "archived": false},
                {"id": "stored", "agent_name": names["stored"], "name": null, "started_at": "2026-10-29T10:00:00.000Z", "active_at": "2026-10-29T10:00:00.000Z", "live": false, "terminal": false, "working": false, "dialogs": [], "archived": false},
            ])
        );
    }

    fn write_stored(fixture: &Fixture) {
        let cwd = fixture.project.path().display().to_string();
        write_session(
            fixture.sessions.path(),
            "stored",
            &cwd,
            &[
                r#"{"type":"session_info","id":"1","parentId":null,"timestamp":"t","name":"Earlier"}"#,
                r#"{"type":"message","id":"2","parentId":"1","timestamp":"t","message":{"role":"user","content":[{"type":"text","text":"before"}]}}"#,
            ],
        );
    }

    #[tokio::test]
    async fn opening_a_stored_session_reads_its_history_without_waking_pi() {
        let fixture = fixture();
        let cwd = fixture.project.path().display().to_string();
        write_stored(&fixture);

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"resume","session_id":"stored"}"#)
            .await;
        let history = fixture
            .ask(r#"{"id":2,"cmd":"history","session_id":"stored"}"#)
            .await;
        let sessions = fixture.ask(r#"{"id":3,"cmd":"sessions"}"#).await;

        assert_eq!(
            reply["session"],
            json!({"id": "stored", "cwd": cwd, "name": "Earlier", "live": false, "terminal": false})
        );
        assert_eq!(
            history,
            json!({
                "id": 2,
                "ok": true,
                "messages": [{"role": "user", "content": [{"type": "text", "text": "before"}]}],
                "streaming": false,
                "compacting": false,
                "seq": 0,
                "dialogs": [],
                "draft": null,
                "running": [],
                "steering": [],
                "followUp": [],
            })
        );
        assert_eq!(sessions["directories"][0]["sessions"][0]["live"], false);
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn the_first_prompt_wakes_a_stored_session_and_gets_its_reply() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        write_stored(&fixture);

        let prompt = fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"stored","text":"hello"}"#)
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let history = fixture
            .ask(r#"{"id":2,"cmd":"history","session_id":"stored"}"#)
            .await;
        let sessions = fixture.ask(r#"{"id":3,"cmd":"sessions"}"#).await;

        assert_eq!(prompt["ok"], true, "{prompt}");
        assert_eq!(history["messages"][0]["content"][0]["text"], "before");
        assert_eq!(history["messages"][2]["content"][0]["text"], "echo: hello");
        assert_eq!(sessions["directories"][0]["sessions"][0]["live"], true);
    }

    #[tokio::test]
    async fn model_and_thinking_changes_compaction_and_bash_wake_a_stored_session() {
        for command in [
            r#""cmd":"set_model","provider":"stand-in","model_id":"stand-in-text""#,
            r#""cmd":"set_thinking_level","level":"high""#,
            r#""cmd":"compact""#,
            r#""cmd":"bash","command":"ls""#,
        ] {
            let fixture = fixture();
            write_stored(&fixture);

            let reply = fixture
                .ask(&format!(r#"{{"id":1,{command},"session_id":"stored"}}"#))
                .await;

            assert_eq!(reply["ok"], true, "{command}: {reply}");
            assert!(fixture.daemon.live.lock().await.contains_key("stored"));
        }
    }

    #[tokio::test]
    async fn reads_stops_closing_and_answers_leave_a_stored_session_asleep() {
        let fixture = fixture();
        write_stored(&fixture);

        for command in [
            r#""cmd":"state""#,
            r#""cmd":"stats""#,
            r#""cmd":"commands""#,
            r#""cmd":"abort""#,
            r#""cmd":"abort_bash""#,
            r#""cmd":"close""#,
            r#""cmd":"answer","dialog_id":"d1","cancelled":true"#,
        ] {
            let reply = fixture
                .ask(&format!(r#"{{"id":1,{command},"session_id":"stored"}}"#))
                .await;

            assert!(
                reply["error"].as_str().unwrap().contains("is not open"),
                "{command}: {reply}"
            );
        }
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn a_stored_session_carries_its_images_by_reference_and_answers_them_asleep() {
        let fixture = fixture();
        let cwd = fixture.project.path().display().to_string();
        let image = png(40, 20);
        write_session(
            fixture.sessions.path(),
            "stored",
            &cwd,
            &[&format!(
                r#"{{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{{"role":"user","content":[{{"type":"image","data":"{image}","mimeType":"image/png"}}]}}}}"#
            )],
        );

        let reference = images::reference(&image);

        let history = fixture
            .ask(r#"{"id":1,"cmd":"history","session_id":"stored"}"#)
            .await;
        let answer = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"images","session_id":"stored","images":["{reference}"]}}"#
            ))
            .await;

        assert_eq!(
            history["messages"][0]["content"][0],
            json!({"type": "image", "image": reference, "mimeType": "image/png"})
        );
        assert_eq!(answer["images"][&reference]["data"], image);
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn history_read_from_disk_equals_what_pi_returns_while_it_still_writes() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"run a tool"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("tool_execution_start")).await;

        let from_pi = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;
        let file = store::find(fixture.sessions.path(), &id).unwrap().path;

        assert_eq!(from_pi["messages"].as_array().unwrap().len(), 2);
        assert_eq!(
            json!(context::messages(&file).unwrap()),
            from_pi["messages"]
        );
    }

    #[tokio::test]
    async fn history_read_from_disk_equals_what_pi_returns_for_a_finished_session() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        for text in ["hello", "again"] {
            fixture
                .ask(&format!(
                    r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"{text}"}}"#
                ))
                .await;
            next_event(&mut events, pi_event("agent_settled")).await;
        }
        let from_pi = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;
        fixture
            .ask(&format!(r#"{{"id":4,"cmd":"close","session_id":"{id}"}}"#))
            .await;

        let from_disk = fixture
            .ask(&format!(
                r#"{{"id":5,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(from_pi["messages"].as_array().unwrap().len(), 4);
        assert_eq!(from_disk["messages"], from_pi["messages"]);
    }

    #[tokio::test]
    async fn a_closed_session_resumes_where_it_left_off() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"hello"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        fixture
            .ask(&format!(r#"{{"id":3,"cmd":"close","session_id":"{id}"}}"#))
            .await;
        next_event(&mut events, |event| event["event"] == "closed").await;

        let reply = fixture
            .ask(&format!(r#"{{"id":4,"cmd":"resume","session_id":"{id}"}}"#))
            .await;
        let history = fixture
            .ask(&format!(
                r#"{{"id":5,"cmd":"history","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply["ok"], true, "{reply}");
        assert_eq!(history["messages"][1]["content"][0]["text"], "echo: hello");
    }

    #[tokio::test]
    async fn two_first_actions_at_once_wake_one_process() {
        let fixture = fixture();
        write_stored(&fixture);

        let (first, second) = tokio::join!(
            fixture.ask(r#"{"id":1,"cmd":"models","session_id":"stored"}"#),
            fixture.ask(r#"{"id":2,"cmd":"thinking_levels","session_id":"stored"}"#),
        );

        let file = store::path(fixture.sessions.path(), "stored").unwrap();
        let processes = std::process::Command::new("pgrep")
            .args(["-cf", &file.display().to_string()])
            .output()
            .unwrap();

        assert_eq!(first["ok"], true, "{first}");
        assert_eq!(second["ok"], true, "{second}");
        assert_eq!(String::from_utf8_lossy(&processes.stdout).trim(), "1");
    }

    #[tokio::test]
    async fn a_session_cannot_be_resumed_while_its_pi_is_still_closing() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"linger"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;

        let pi = fixture.daemon.awake(&id).await.unwrap();

        let daemon = fixture.daemon.clone();
        let close_request = request(&format!(r#"{{"id":3,"cmd":"close","session_id":"{id}"}}"#));
        let close = tokio::spawn(async move { daemon.handle(close_request).await });
        until(|| pi.is_closing()).await;
        let resumed = fixture
            .ask(&format!(r#"{{"id":4,"cmd":"resume","session_id":"{id}"}}"#))
            .await;
        fixture.release();
        let closed = close.await.unwrap();

        assert_eq!(closed["ok"], true);
        assert_eq!(resumed["ok"], false);
        assert!(resumed["error"].as_str().unwrap().contains("is closing"));
    }

    #[tokio::test]
    async fn a_session_woken_right_after_closing_stays_open() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"outlive"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let old = Arc::downgrade(&fixture.daemon.awake(&id).await.unwrap());

        fixture
            .ask(&format!(r#"{{"id":3,"cmd":"close","session_id":"{id}"}}"#))
            .await;
        fixture
            .ask(&format!(r#"{{"id":4,"cmd":"models","session_id":"{id}"}}"#))
            .await;
        fixture.release();
        until(|| old.strong_count() == 0).await;
        let prompt = fixture
            .ask(&format!(
                r#"{{"id":5,"cmd":"prompt","session_id":"{id}","text":"again"}}"#
            ))
            .await;
        let closed = std::iter::from_fn(|| events.try_recv().ok())
            .filter(|event| event["event"] == "closed")
            .count();

        assert_eq!(prompt["ok"], true, "{prompt}");
        assert_eq!(closed, 1);
    }

    #[tokio::test]
    async fn resuming_a_live_session_reports_the_name_pi_stored_since() {
        let fixture = fixture();
        let cwd = fixture.project.path().display().to_string();
        let path = write_session(fixture.sessions.path(), "stored", &cwd, &[]);
        fixture
            .ask(r#"{"id":1,"cmd":"models","session_id":"stored"}"#)
            .await;
        let renamed =
            r#"{"type":"session_info","id":"9","parentId":null,"timestamp":"t","name":"Renamed"}"#;
        std::fs::write(
            &path,
            std::fs::read_to_string(&path).unwrap() + renamed + "\n",
        )
        .unwrap();

        let again = fixture
            .ask(r#"{"id":2,"cmd":"resume","session_id":"stored"}"#)
            .await;

        assert_eq!(again["session"]["live"], true);
        assert_eq!(again["session"]["name"], "Renamed");
    }

    #[tokio::test]
    async fn a_pi_that_exits_on_its_own_closes_its_session() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        let prompt = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"crash"}}"#
            ))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;

        assert_eq!(prompt["ok"], false);
        assert!(prompt["error"].as_str().unwrap().contains("pi exited"));
        assert_eq!(closed["session_id"], id);
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn resuming_an_unknown_session_fails() {
        let fixture = fixture();

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"resume","session_id":"ghost"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("no stored session ghost")
        );
    }

    #[tokio::test]
    async fn a_pi_in_a_terminal_is_listed_as_a_live_terminal_session() {
        let fixture = fixture();
        let (_terminal, attached) = fixture.terminal("tui").await;

        let reply = fixture.ask(r#"{"id":1,"cmd":"sessions"}"#).await;

        attached.unwrap();
        let names = fixture.daemon.names.of([]).unwrap();
        assert_eq!(
            reply["directories"][0]["sessions"],
            json!([{"id": "tui", "agent_name": names["tui"], "name": "In the terminal", "started_at": null, "active_at": null, "live": true, "terminal": true, "working": false, "dialogs": [], "archived": false}])
        );
    }

    #[tokio::test]
    async fn a_prompt_from_the_phone_runs_in_the_terminal_and_streams_back() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_terminal, _) = fixture.terminal("tui").await;

        let prompt = fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"hello"}"#)
            .await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;
        let history = fixture
            .ask(r#"{"id":2,"cmd":"history","session_id":"tui"}"#)
            .await;

        assert_eq!(prompt["ok"], true, "{prompt}");
        assert_eq!(settled["session_id"], "tui");
        assert_eq!(history["messages"][1]["content"][0]["text"], "echo: hello");
    }

    #[tokio::test]
    async fn abort_stops_a_run_in_the_terminal() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_terminal, _) = fixture.terminal("tui").await;
        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"wait"}"#)
            .await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"abort","session_id":"tui"}"#)
            .await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;

        assert_eq!(reply["ok"], true, "{reply}");
        assert_eq!(settled["pi"]["aborted"], true);
    }

    #[tokio::test]
    async fn resuming_a_terminal_session_starts_no_second_pi() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_terminal, _) = fixture.terminal("tui").await;
        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"hello"}"#)
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"resume","session_id":"tui"}"#)
            .await;

        assert_eq!(reply["session"]["terminal"], true, "{reply}");
        assert!(fixture.daemon.live.lock().await["tui"].terminal());
    }

    #[tokio::test]
    async fn close_leaves_a_terminal_session_running() {
        let fixture = fixture();
        let (_terminal, _) = fixture.terminal("tui").await;

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"close","session_id":"tui"}"#)
            .await;
        let prompt = fixture
            .ask(r#"{"id":2,"cmd":"prompt","session_id":"tui","text":"hello"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("runs in a terminal")
        );
        assert_eq!(prompt["ok"], true, "{prompt}");
    }

    async fn listed(fixture: &Fixture, id: &str) -> Option<Value> {
        let reply = fixture.ask(r#"{"id":99,"cmd":"sessions"}"#).await;
        reply["directories"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|directory| directory["sessions"].as_array().unwrap().clone())
            .find(|session| session["id"] == id)
    }

    #[tokio::test]
    async fn hello_answers_with_the_protocol_version() {
        let reply = fixture().ask(r#"{"id":1,"cmd":"hello"}"#).await;

        assert_eq!(reply, json!({"id": 1, "ok": true, "protocol": 1}));
    }

    #[tokio::test]
    async fn an_archived_session_is_listed_as_archived_until_it_is_restored() {
        let fixture = fixture();
        let path = write_session(fixture.sessions.path(), "old", "/work/one", &[]);
        let contents = std::fs::read(&path).unwrap();

        let archive = fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"old"}"#)
            .await;
        let archived = listed(&fixture, "old").await.unwrap();
        let restore = fixture
            .ask(r#"{"id":2,"cmd":"restore","session_id":"old"}"#)
            .await;
        let restored = listed(&fixture, "old").await.unwrap();

        assert_eq!(archive, json!({"id": 1, "ok": true}));
        assert_eq!(archived["archived"], true);
        assert_eq!(restore, json!({"id": 2, "ok": true}));
        assert_eq!(restored["archived"], false);
        assert_eq!(std::fs::read(&path).unwrap(), contents);
    }

    #[tokio::test]
    async fn delete_moves_an_archived_session_to_the_trash() {
        let fixture = fixture();
        let path = write_session(fixture.sessions.path(), "old", "/work/one", &[]);
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"old"}"#)
            .await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"delete","session_id":"old"}"#)
            .await;

        assert_eq!(reply, json!({"id": 2, "ok": true}));
        assert!(!path.exists());
        assert!(path.with_extension("jsonl.trashed").exists());
        assert_eq!(listed(&fixture, "old").await, None);
        assert!(fixture.daemon.archive.ids().is_empty());
    }

    #[tokio::test]
    async fn delete_refuses_a_session_that_is_not_archived() {
        let fixture = fixture();
        let path = write_session(fixture.sessions.path(), "old", "/work/one", &[]);

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"delete","session_id":"old"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(reply["error"].as_str().unwrap().contains("is not archived"));
        assert!(path.exists());
    }

    async fn prompted(fixture: &Fixture, events: &mut broadcast::Receiver<Value>, id: &str) {
        let reply = fixture
            .ask(&format!(
                r#"{{"id":90,"cmd":"prompt","session_id":"{id}","text":"hello"}}"#
            ))
            .await;
        assert_eq!(reply["ok"], true, "{reply}");
        next_event(events, pi_event("agent_settled")).await;
    }

    #[tokio::test]
    async fn archive_puts_an_idle_live_session_to_sleep() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        prompted(&fixture, &mut events, &id).await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"archive","session_id":"{id}"}}"#
            ))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;

        assert_eq!(reply, json!({"id": 3, "ok": true}));
        assert_eq!(closed["session_id"], id);
        let session = listed(&fixture, &id).await.unwrap();
        assert_eq!(session["live"], false);
        assert_eq!(session["archived"], true);
    }

    #[tokio::test]
    async fn archive_refuses_a_working_session() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"archive","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("is working; finish or stop it first"),
            "{reply}"
        );
        let session = listed(&fixture, &id).await.unwrap();
        assert_eq!(session["live"], true);
        assert_eq!(session["archived"], false);
    }

    #[tokio::test]
    async fn archive_refuses_a_session_asking_a_question() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (id, _) = dialog(&fixture, &mut events, "ask").await;

        let reply = fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"archive","session_id":"{id}"}}"#
            ))
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("is asking a question; finish or stop it first"),
            "{reply}"
        );
        assert_eq!(listed(&fixture, &id).await.unwrap()["archived"], false);
    }

    #[tokio::test]
    async fn archive_leaves_a_terminal_session_alone() {
        let fixture = fixture();
        let (_terminal, _) = fixture.terminal("tui").await;

        let reply = fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"tui"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("runs in a terminal")
        );
        let session = listed(&fixture, "tui").await.unwrap();
        assert_eq!(session["live"], true);
        assert_eq!(session["archived"], false);
    }

    #[tokio::test]
    async fn delete_closes_an_archived_session_woken_since() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;
        prompted(&fixture, &mut events, &id).await;
        let path = store::find(fixture.sessions.path(), &id).unwrap().path;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"archive","session_id":"{id}"}}"#
            ))
            .await;
        next_event(&mut events, |event| event["event"] == "closed").await;
        prompted(&fixture, &mut events, &id).await;

        let reply = fixture
            .ask(&format!(r#"{{"id":4,"cmd":"delete","session_id":"{id}"}}"#))
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;

        assert_eq!(reply, json!({"id": 4, "ok": true}));
        assert_eq!(closed["session_id"], id);
        assert!(!path.exists());
        assert_eq!(listed(&fixture, &id).await, None);
    }

    #[tokio::test]
    async fn delete_leaves_a_terminal_session_alone() {
        let fixture = fixture();
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"tui"}"#)
            .await;
        let (_terminal, _) = fixture.terminal("tui").await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"delete","session_id":"tui"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("runs in a terminal")
        );
        assert_eq!(listed(&fixture, "tui").await.unwrap()["live"], true);
    }

    #[tokio::test]
    async fn a_session_the_trash_refuses_stays_archived_and_the_error_says_why() {
        let fixture = fixture();
        let path = write_session(fixture.sessions.path(), "refused", "/work/one", &[]);
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"refused"}"#)
            .await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"delete","session_id":"refused"}"#)
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("trash: cannot trash"),
            "{reply}"
        );
        assert!(path.exists());
        assert!(fixture.daemon.archive.contains("refused"));
    }

    #[tokio::test]
    async fn a_trash_command_that_cannot_run_keeps_the_session() {
        let fixture = fixture();
        let path = write_session(fixture.sessions.path(), "old", "/work/one", &[]);
        let daemon = Daemon::new(
            stand_in(),
            Some(fixture.sessions.path().into()),
            fixture.sessions.path().join("pigeon.sock"),
            "/nonexistent/trash".into(),
            unreachable(),
        )
        .unwrap();
        daemon
            .handle(request(r#"{"id":1,"cmd":"archive","session_id":"old"}"#))
            .await;

        let reply = daemon
            .handle(request(r#"{"id":2,"cmd":"delete","session_id":"old"}"#))
            .await;

        assert_eq!(reply["ok"], false);
        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .contains("/nonexistent/trash")
        );
        assert!(path.exists());
        assert!(daemon.archive.contains("old"));
    }

    #[tokio::test]
    async fn a_dialog_answered_in_the_terminal_closes_on_the_phone() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_terminal, _) = fixture.terminal("tui").await;

        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"ask here"}"#)
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "dialog_closed").await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let history = fixture
            .ask(r#"{"id":2,"cmd":"history","session_id":"tui"}"#)
            .await;
        let relayed = std::iter::from_fn(|| events.try_recv().ok())
            .any(|event| event["pi"]["type"] == "extension_ui_closed");

        assert_eq!(
            closed,
            json!({"event": "dialog_closed", "session_id": "tui", "dialog_id": "here-1"})
        );
        assert_eq!(history["dialogs"], json!([]));
        assert!(!relayed);
    }

    #[tokio::test]
    async fn a_terminal_pi_that_crashes_closes_its_session() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_terminal, _) = fixture.terminal("tui").await;

        let prompt = fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"crash"}"#)
            .await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;

        assert!(prompt["error"].as_str().unwrap().contains("pi exited"));
        assert_eq!(closed["session_id"], "tui");
    }

    #[tokio::test]
    async fn a_session_whose_terminal_pi_is_gone_resumes_in_pigeond() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (mut terminal, _) = fixture.terminal("tui").await;
        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"hello"}"#)
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        terminal.kill().await.unwrap();
        next_event(&mut events, |event| event["event"] == "closed").await;

        let reply = fixture
            .ask(r#"{"id":2,"cmd":"resume","session_id":"tui"}"#)
            .await;
        let history = fixture
            .ask(r#"{"id":3,"cmd":"history","session_id":"tui"}"#)
            .await;

        assert_eq!(reply["session"]["terminal"], false, "{reply}");
        assert_eq!(history["messages"][1]["content"][0]["text"], "echo: hello");
    }

    #[tokio::test]
    async fn a_terminal_pi_takes_over_a_session_pigeond_runs() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let id = fixture.start().await;

        let (_terminal, attached) = fixture.terminal(&id).await;
        let closed = next_event(&mut events, |event| event["event"] == "closed").await;
        let prompt = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"hello"}}"#
            ))
            .await;

        attached.unwrap();
        assert_eq!(closed["session_id"], id);
        assert_eq!(prompt["ok"], true, "{prompt}");
        assert!(fixture.daemon.live.lock().await[&id].terminal());
    }

    #[tokio::test]
    async fn a_terminal_pi_that_joins_again_takes_its_session_back() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_before, _) = fixture.terminal("tui").await;

        let (_after, attached) = fixture.terminal("tui").await;
        let prompt = fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"hello"}"#)
            .await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;

        attached.unwrap();
        assert_eq!(prompt["ok"], true, "{prompt}");
        assert_eq!(settled["session_id"], "tui");
        assert_eq!(fixture.daemon.live.lock().await.len(), 1);
    }

    #[tokio::test]
    async fn a_session_taken_over_hears_nothing_more_from_its_old_pi() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (_before, _) = fixture.terminal("tui").await;
        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"tui","text":"hold"}"#)
            .await;
        let old = Arc::downgrade(&fixture.daemon.live.lock().await["tui"]);

        let (_after, _) = fixture.terminal("tui").await;
        fixture.release();
        until(|| old.strong_count() == 0).await;
        let stale = std::iter::from_fn(|| events.try_recv().ok())
            .any(|event| event["pi"]["type"] == "agent_settled");

        assert!(!stale);
    }

    #[tokio::test]
    async fn a_terminal_that_sends_no_session_header_is_turned_away() {
        let fixture = fixture();
        let (client, server) = UnixStream::pair().unwrap();
        let (_, mut write) = client.into_split();
        tokio::io::AsyncWriteExt::write_all(&mut write, b"{\"type\":\"prompt\"}\n")
            .await
            .unwrap();

        let attached = fixture.daemon.attach(server).await;

        assert!(
            attached
                .unwrap_err()
                .to_string()
                .contains("instead of a session header")
        );
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    async fn recalled(fixture: &Fixture, line: &str) -> Value {
        let (client, server) = UnixStream::pair().unwrap();
        let (read, mut write) = client.into_split();
        write
            .write_all(format!("{line}\n").as_bytes())
            .await
            .unwrap();

        fixture.daemon.attach(server).await.unwrap();

        let reply = BufReader::new(read)
            .lines()
            .next_line()
            .await
            .unwrap()
            .unwrap();
        serde_json::from_str(&reply).unwrap()
    }

    #[tokio::test]
    async fn a_recall_request_on_the_socket_is_answered_without_a_session() {
        let fixture = fixture();
        write_session(
            fixture.sessions.path(),
            "old",
            "/work/one",
            &[
                r#"{"type":"message","id":"1","parentId":null,"timestamp":"t","message":{"role":"user","content":"the socket"}}"#,
            ],
        );

        let reply = recalled(&fixture, r#"{"type":"search","keywords":"socket"}"#).await;

        assert!(
            reply["text"]
                .as_str()
                .unwrap()
                .contains("session old, line 2")
        );
        assert!(fixture.daemon.live.lock().await.is_empty());
    }

    #[tokio::test]
    async fn a_failed_recall_answers_with_its_error() {
        let fixture = fixture();

        let reply = recalled(&fixture, r#"{"type":"read","session_id":"nope","line":1}"#).await;

        assert!(
            reply["error"]
                .as_str()
                .is_some_and(|error| error.starts_with("no session nope")),
            "{reply}"
        );
    }

    async fn agent_name(fixture: &Fixture, id: &str) -> String {
        listed(fixture, id).await.unwrap()["agent_name"]
            .as_str()
            .unwrap()
            .to_string()
    }

    async fn sent(fixture: &Fixture, from: &str, to: &str, message: &str) -> Value {
        let line = json!({"type": "send", "from": from, "session_name": to, "message": message});
        recalled(fixture, &line.to_string()).await
    }

    #[tokio::test]
    async fn a_session_keeps_its_agent_name_through_waking_and_a_restart() {
        let fixture = fixture();
        write_stored(&fixture);
        let mut events = fixture.daemon.subscribe();

        let asleep = agent_name(&fixture, "stored").await;
        fixture
            .ask(r#"{"id":1,"cmd":"prompt","session_id":"stored","text":"hello"}"#)
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;
        let awake = agent_name(&fixture, "stored").await;
        fixture
            .ask(r#"{"id":2,"cmd":"close","session_id":"stored"}"#)
            .await;
        let path = store::path(fixture.sessions.path(), "stored").unwrap();
        let moved = std::fs::read_to_string(&path).unwrap().replace(
            &fixture.project.path().display().to_string(),
            "/work/elsewhere",
        );
        std::fs::write(&path, moved).unwrap();
        let restarted = Daemon::new(
            stand_in(),
            Some(fixture.sessions.path().into()),
            fixture.sessions.path().join("pigeon.sock"),
            trash(),
            unreachable(),
        )
        .unwrap();
        let after = restarted
            .handle(request(r#"{"id":2,"cmd":"sessions"}"#))
            .await;

        assert_eq!(awake, asleep);
        assert_eq!(after["directories"][0]["sessions"][0]["agent_name"], asleep);
    }

    #[tokio::test]
    async fn a_message_to_an_idle_session_starts_it_marked_with_the_sender() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let target = fixture.start().await;
        let (from, to) = (
            agent_name(&fixture, &sender).await,
            agent_name(&fixture, &target).await,
        );
        let mut events = fixture.daemon.subscribe();

        let reply = sent(&fixture, &sender, &to, "Is the build green?").await;
        let answer = next_event(&mut events, pi_event("message_end")).await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, false, &json!("started"))})
        );
        assert_eq!(answer["session_id"], target.as_str());
        assert_eq!(
            answer["pi"]["message"]["content"][0]["text"],
            peers::marked(&from, "Is the build green?")
        );
    }

    #[tokio::test]
    async fn a_message_to_a_busy_session_is_queued_as_a_follow_up() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let target = fixture.start().await;
        let (from, to) = (
            agent_name(&fixture, &sender).await,
            agent_name(&fixture, &target).await,
        );
        let mut events = fixture.daemon.subscribe();
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{target}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_start")).await;

        let reply = sent(&fixture, &sender, &to, "Done yet?").await;
        let queue = next_event(&mut events, pi_event("queue_update")).await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, false, &json!("queued"))})
        );
        assert_eq!(
            queue["pi"]["followUp"],
            json!([peers::marked(&from, "Done yet?")])
        );
    }

    #[tokio::test]
    async fn a_message_wakes_a_sleeping_session() {
        let fixture = fixture();
        let sender = fixture.start().await;
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;
        let mut events = fixture.daemon.subscribe();

        let reply = sent(&fixture, &sender, &to, "Wake up").await;
        let read = next_event(&mut events, pi_event("message_end")).await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, true, &json!("started"))})
        );
        assert_eq!(read["session_id"], "stored");
        assert_eq!(
            read["pi"]["message"]["content"][0]["text"],
            peers::marked(&agent_name(&fixture, &sender).await, "Wake up")
        );
    }

    #[tokio::test]
    async fn a_message_reaches_a_session_running_in_a_terminal() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let (_terminal, attached) = fixture.terminal("tui").await;
        attached.unwrap();
        let to = agent_name(&fixture, "tui").await;

        let reply = sent(&fixture, &sender, &to, "Hello, terminal").await;
        let read = next_event(&mut events, pi_event("message_end")).await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, false, &json!("started"))})
        );
        assert_eq!(read["session_id"], "tui");
    }

    #[tokio::test]
    async fn an_archived_session_cannot_be_messaged() {
        let fixture = fixture();
        let sender = fixture.start().await;
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"stored"}"#)
            .await;

        let reply = sent(&fixture, &sender, &to, "Still there?").await;

        assert_eq!(
            reply,
            json!({"error": format!("no session is named {to}; list_sessions gives the names")})
        );
        assert!(fixture.daemon.live.lock().await.get("stored").is_none());
    }

    #[tokio::test]
    async fn a_deleted_session_gives_up_its_name() {
        let fixture = fixture();
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"stored"}"#)
            .await;

        fixture
            .ask(r#"{"id":2,"cmd":"delete","session_id":"stored"}"#)
            .await;

        assert_eq!(fixture.daemon.names.named(&to), None);
    }

    #[tokio::test]
    async fn a_message_answers_with_the_name_as_given_out() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;

        let reply = sent(&fixture, &sender, &to.to_uppercase(), "Hi").await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, false, &json!("started"))})
        );
    }

    #[tokio::test]
    async fn a_message_to_an_unknown_name_points_at_list_sessions() {
        let fixture = fixture();
        let sender = fixture.start().await;

        let reply = sent(&fixture, &sender, "pigeon-no-such", "Hello?").await;

        assert_eq!(
            reply,
            json!({"error": "no session is named pigeon-no-such; list_sessions gives the names"})
        );
    }

    #[tokio::test]
    async fn the_session_list_shows_who_is_doing_what_without_the_archived() {
        let fixture = fixture();
        let sender = fixture.start().await;
        write_session(
            fixture.sessions.path(),
            "stored",
            &fixture.project.path().display().to_string(),
            &[
                r#"{"type":"session_info","id":"1","parentId":null,"timestamp":"2026-10-29T10:00:00.000Z","name":"Earlier"}"#,
                r#"{"type":"message","id":"2","parentId":"1","timestamp":"2026-10-29T10:05:00.000Z","message":{"role":"user","content":"before"}}"#,
            ],
        );
        write_session(fixture.sessions.path(), "old", "/work/old", &[]);
        fixture
            .ask(r#"{"id":1,"cmd":"archive","session_id":"old"}"#)
            .await;
        let (you, asleep) = (
            agent_name(&fixture, &sender).await,
            agent_name(&fixture, "stored").await,
        );

        let reply = recalled(
            &fixture,
            &json!({"type": "list", "from": sender}).to_string(),
        )
        .await;

        let text = reply["text"].as_str().unwrap();
        let cwd = fixture.project.path().display();
        assert!(
            text.contains(&format!("{you} (you) · Untitled · {cwd}\nidle")),
            "{text}"
        );
        assert!(
            text.contains(&format!("{asleep} · Earlier · {cwd}\nasleep, idle for ")),
            "{text}"
        );
        assert!(text.contains("last asked: before"), "{text}");
        assert!(!text.contains("/work/old"), "{text}");
        assert!(text.starts_with(&format!("{you} (you)")), "{text}");
    }

    async fn peer(fixture: &Fixture, request: Value) -> Value {
        recalled(fixture, &request.to_string()).await
    }

    async fn live_in(fixture: &Fixture, cwd: &Path) -> String {
        let live = fixture.daemon.live.lock().await;
        live.values().find(|pi| pi.cwd == cwd).unwrap().id.clone()
    }

    fn said_in(session_id: &str) -> impl Fn(&Value) -> bool {
        let session_id = session_id.to_string();
        move |event| {
            event["session_id"] == session_id.as_str()
                && event["pi"]["type"] == "message_end"
                && event["pi"]["message"]["role"] == "user"
        }
    }

    fn text_of(event: &Value) -> &str {
        event["pi"]["message"]["content"][0]["text"]
            .as_str()
            .unwrap()
    }

    async fn working(fixture: &Fixture, events: &mut broadcast::Receiver<Value>) -> String {
        let id = fixture.start().await;
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{id}","text":"wait"}}"#
            ))
            .await;
        next_event(events, pi_event("agent_start")).await;
        id
    }

    #[tokio::test]
    async fn a_session_starts_another_in_a_directory_beside_its_own_on_a_first_message() {
        let fixture = fixture();
        let caller = fixture.start().await;
        let from = agent_name(&fixture, &caller).await;
        let sub = fixture.project.path().join("sub");
        std::fs::create_dir(&sub).unwrap();
        let project = fixture
            .project
            .path()
            .file_name()
            .unwrap()
            .to_str()
            .unwrap();
        let mut events = fixture.daemon.subscribe();

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": format!("../{project}/sub"), "message": "Build it"}),
        )
        .await;
        let started = live_in(&fixture, &sub).await;
        let read = next_event(&mut events, said_in(&started)).await;

        let name = agent_name(&fixture, &started).await;
        assert_eq!(
            reply,
            json!({"text": format!("Started {name}. It is on your message. {name} writes back if it has something to say, so there is nothing more to do about it now.")})
        );
        assert_eq!(text_of(&read), peers::marked(&from, "Build it"));
    }

    #[tokio::test]
    async fn a_session_started_with_a_model_runs_on_it_and_waits() {
        let fixture = fixture();
        let caller = fixture.start().await;
        let cwd = fixture.project.path().join("other");
        std::fs::create_dir(&cwd).unwrap();

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": cwd, "model": "stand-in/stand-in-text"}),
        )
        .await;
        let started = live_in(&fixture, &cwd).await;
        let state = fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"state","session_id":"{started}"}}"#
            ))
            .await;

        assert!(
            reply["text"]
                .as_str()
                .unwrap()
                .ends_with(". It waits for a message."),
            "{reply}"
        );
        assert_eq!(state["model"]["id"], "stand-in-text");
    }

    #[tokio::test]
    async fn a_model_not_given_as_provider_and_id_is_refused_before_anything_starts() {
        let fixture = fixture();
        let caller = fixture.start().await;

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": ".", "model": "opus"}),
        )
        .await;

        assert_eq!(reply, json!({"error": "the model opus is not provider/id"}));
        assert_eq!(fixture.daemon.live.lock().await.len(), 1);
    }

    #[tokio::test]
    async fn a_model_pi_refuses_is_reported_with_the_started_session_and_no_message_sent() {
        let fixture = fixture();
        let caller = fixture.start().await;

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": ".", "model": "nobody/nothing", "message": "Go"}),
        )
        .await;

        let error = reply["error"].as_str().unwrap();
        assert!(error.starts_with("Started "), "{error}");
        assert!(
            error.ends_with(
                "Its model stays as it was, and it has no message yet: Model not found: nobody/nothing"
            ),
            "{error}"
        );
    }

    #[tokio::test]
    async fn a_session_is_not_started_in_a_directory_that_does_not_exist() {
        let fixture = fixture();
        let caller = fixture.start().await;

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": "missing"}),
        )
        .await;

        assert!(
            reply["error"]
                .as_str()
                .unwrap()
                .starts_with("no directory missing: "),
            "{reply}"
        );
    }

    #[tokio::test]
    async fn a_session_starts_another_in_a_folder_under_home_given_with_a_tilde() {
        let fixture = fixture();
        let caller = fixture.start().await;
        let folder = tempfile::tempdir_in(dirs::home_dir().unwrap()).unwrap();
        let name = folder.path().file_name().unwrap().to_str().unwrap();

        let reply = peer(
            &fixture,
            json!({"type": "start", "from": caller, "cwd": format!("~/{name}")}),
        )
        .await;

        assert!(reply["text"].is_string(), "{reply}");
        live_in(&fixture, &std::fs::canonicalize(folder.path()).unwrap()).await;
    }

    #[tokio::test]
    async fn a_slash_command_reaches_the_session_as_typed() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;
        let mut events = fixture.daemon.subscribe();

        sent(&fixture, &sender, &to, "/skill:review the diff").await;
        let read = next_event(&mut events, said_in(&target)).await;

        assert_eq!(text_of(&read), "/skill:review the diff");
    }

    #[tokio::test]
    async fn an_extension_command_sent_to_a_session_says_it_was_given_the_command() {
        let fixture = fixture();
        let sender = fixture.start().await;
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;

        let reply = sent(&fixture, &sender, &to, "/gate").await;

        assert_eq!(
            reply,
            json!({"text": peers::delivered(&to, false, &json!("handled"))})
        );
    }

    #[tokio::test]
    async fn stopping_a_session_aborts_its_run_and_leaves_it_waiting_for_a_message() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "stop", "session_name": to})).await;
        let settled = next_event(&mut events, pi_event("agent_settled")).await;

        assert_eq!(
            reply,
            json!({"text": format!("Stopped {to}. It waits for the next message.")})
        );
        assert_eq!(settled["pi"]["aborted"], true);
    }

    #[tokio::test]
    async fn closing_an_idle_session_puts_it_to_sleep_and_says_any_message_wakes_it() {
        let fixture = fixture();
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "close", "session_name": to})).await;

        assert_eq!(
            reply,
            json!({"text": format!("Closed {to}. Any message wakes it, so send one only with new work.")})
        );
        assert!(fixture.daemon.live.lock().await.get(&target).is_none());
        assert_eq!(fixture.daemon.names.named(&to), Some((target, to)));
    }

    #[tokio::test]
    async fn closing_a_working_session_is_refused() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "close", "session_name": to})).await;

        assert_eq!(
            reply,
            json!({"error": format!("{to} is working; finish or stop it first")})
        );
        assert!(fixture.daemon.live.lock().await.get(&target).is_some());
    }

    #[tokio::test]
    async fn closing_a_terminal_session_is_refused() {
        let fixture = fixture();
        let (_terminal, attached) = fixture.terminal("tui").await;
        attached.unwrap();
        let to = agent_name(&fixture, "tui").await;

        let reply = peer(&fixture, json!({"type": "close", "session_name": to})).await;

        assert_eq!(
            reply,
            json!({"error": format!("{to} runs in a terminal; only its terminal closes it")})
        );
    }

    #[tokio::test]
    async fn peeking_shows_a_sleeping_session_and_its_latest_turns_without_waking_it() {
        let fixture = fixture();
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;

        let reply = peer(&fixture, json!({"type": "peek", "session_name": to})).await;

        let text = reply["text"].as_str().unwrap();
        assert!(text.starts_with(&format!("{to} · Earlier · ")), "{text}");
        assert!(text.contains("\nasleep"), "{text}");
        assert!(text.ends_with("\n\nasked: before"), "{text}");
        assert!(fixture.daemon.live.lock().await.get("stored").is_none());
    }

    #[tokio::test]
    async fn peeking_shows_the_question_a_session_asks() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (target, _) = dialog(&fixture, &mut events, "ask").await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "peek", "session_name": to})).await;

        let text = reply["text"].as_str().unwrap();
        assert!(
            text.contains("\nasking the person: Pick one (one of: a, b)"),
            "{text}"
        );
        assert!(text.ends_with("\n\nasked: ask"), "{text}");
    }

    #[tokio::test]
    async fn waiting_on_an_idle_session_answers_at_once_with_its_latest() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;
        let mut events = fixture.daemon.subscribe();
        fixture
            .ask(&format!(
                r#"{{"id":2,"cmd":"prompt","session_id":"{target}","text":"hello"}}"#
            ))
            .await;
        next_event(&mut events, pi_event("agent_settled")).await;

        let reply = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;

        assert_eq!(
            reply,
            json!({"text": format!("Session {to} is idle. Its latest: echo: hello")})
        );
    }

    #[tokio::test]
    async fn waiting_on_an_asking_session_answers_with_the_question() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let (target, _) = dialog(&fixture, &mut events, "ask confirm").await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;

        assert_eq!(
            reply,
            json!({"text": format!("Session {to} is asking the person: Sure? There is no undo. (yes or no). answer_question answers it.")})
        );
    }

    #[tokio::test]
    async fn a_waiting_session_ends_its_turn_and_is_told_once_the_other_goes_idle() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        let told = next_event(&mut events, said_in(&waiter)).await;

        assert_eq!(
            reply,
            json!({"text": format!("Waiting. A notice wakes you once {to} goes idle, asks a question or is closed, so end your turn when nothing else is left to do.")})
        );
        assert_eq!(
            text_of(&told),
            peers::notice(&format!("Session {to} is idle."))
        );
    }

    #[tokio::test]
    async fn a_busy_waiter_is_told_after_its_turn_where_the_other_stands_then() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let waiter = working(&fixture, &mut events).await;
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;
        peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;

        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        next_event(&mut events, |event| {
            event["session_id"] == target.as_str() && event["pi"]["type"] == "agent_settled"
        })
        .await;
        peer(&fixture, json!({"type": "close", "session_name": to})).await;
        fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"abort","session_id":"{waiter}"}}"#
            ))
            .await;
        let told = next_event(&mut events, said_in(&waiter)).await;

        assert_eq!(
            text_of(&told),
            peers::notice(&format!("Session {to} was closed."))
        );
    }

    #[tokio::test]
    async fn a_busy_waiter_whose_other_session_works_again_is_told_when_it_next_settles() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let waiter = working(&fixture, &mut events).await;
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;
        peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;

        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        next_event(&mut events, |event| {
            event["session_id"] == target.as_str() && event["pi"]["type"] == "agent_settled"
        })
        .await;
        fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"prompt","session_id":"{target}","text":"finish when read"}}"#
            ))
            .await;
        next_event(&mut events, |event| {
            event["session_id"] == target.as_str() && event["pi"]["type"] == "agent_start"
        })
        .await;
        fixture
            .ask(&format!(
                r#"{{"id":5,"cmd":"abort","session_id":"{waiter}"}}"#
            ))
            .await;
        fixture
            .ask(&format!(
                r#"{{"id":6,"cmd":"state","session_id":"{target}"}}"#
            ))
            .await;
        let told = next_event(&mut events, said_in(&waiter)).await;

        assert_eq!(
            text_of(&told),
            peers::notice(&format!("Session {to} is idle. Its latest: Half done"))
        );
    }

    #[tokio::test]
    async fn waiting_again_on_a_session_already_waited_on_answers_alike_and_tells_once() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;
        let receivers_before_waits = fixture.daemon.events.receiver_count();

        let first = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;
        let again = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to.to_uppercase()}),
        )
        .await;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        next_event(&mut events, said_in(&waiter)).await;
        until(|| fixture.daemon.events.receiver_count() == receivers_before_waits).await;
        fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"prompt","session_id":"{waiter}","text":"hello"}}"#
            ))
            .await;
        let said_next = next_event(&mut events, said_in(&waiter)).await;

        assert_eq!(again, first);
        assert_eq!(text_of(&said_next), "hello");
    }

    #[tokio::test]
    async fn two_sessions_waiting_on_one_are_each_told() {
        let fixture = fixture();
        let first = fixture.start().await;
        let second = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;

        for waiter in [&first, &second] {
            peer(
                &fixture,
                json!({"type": "wait", "from": waiter, "session_name": to}),
            )
            .await;
        }
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        let mut told = HashSet::new();
        for _ in 0..2 {
            let notice = next_event(&mut events, |event| {
                said_in(&first)(event) || said_in(&second)(event)
            })
            .await;
            told.insert(notice["session_id"].as_str().unwrap().to_string());
        }

        assert_eq!(told, HashSet::from([first, second]));
    }

    #[tokio::test]
    async fn waiting_again_after_the_notice_is_told_again() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;
        let wait = json!({"type": "wait", "from": waiter, "session_name": to});
        peer(&fixture, wait.clone()).await;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        next_event(&mut events, said_in(&waiter)).await;
        fixture
            .ask(&format!(
                r#"{{"id":4,"cmd":"prompt","session_id":"{target}","text":"wait"}}"#
            ))
            .await;
        next_event(&mut events, |event| {
            event["session_id"] == target.as_str() && event["pi"]["type"] == "agent_start"
        })
        .await;

        peer(&fixture, wait).await;
        fixture
            .ask(&format!(
                r#"{{"id":5,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        let told = next_event(&mut events, said_in(&waiter)).await;

        assert_eq!(
            text_of(&told),
            peers::notice(&format!("Session {to} is idle."))
        );
    }

    #[tokio::test]
    async fn a_sleeping_waiter_is_woken_to_be_told() {
        let fixture = fixture();
        write_stored(&fixture);
        let mut events = fixture.daemon.subscribe();
        let target = working(&fixture, &mut events).await;
        let to = agent_name(&fixture, &target).await;

        peer(
            &fixture,
            json!({"type": "wait", "from": "stored", "session_name": to}),
        )
        .await;
        fixture
            .ask(&format!(
                r#"{{"id":3,"cmd":"abort","session_id":"{target}"}}"#
            ))
            .await;
        let told = next_event(&mut events, said_in("stored")).await;

        assert!(text_of(&told).starts_with(&format!("<pigeon-notice>\nSession {to} is idle.")));
    }

    #[tokio::test]
    async fn a_wait_ends_with_a_question_the_session_asks_or_its_close() {
        let fixture = fixture();
        let (events, _) = broadcast::channel(4);
        let asked = json!({"session_id": "a", "pi": {"type": "extension_ui_request", "id": "d", "method": "input", "title": "Name it"}});
        let closed = event("closed", object(json!({"session_id": "a"})));

        let asking = {
            let mut receiver = events.subscribe();
            let waiting = fixture.daemon.outcome(&mut receiver, "a", "alpha");
            events
                .send(json!({"session_id": "b", "pi": {"type": "agent_settled"}}))
                .unwrap();
            events.send(asked).unwrap();
            waiting.await
        };
        let gone = {
            let mut receiver = events.subscribe();
            let waiting = fixture.daemon.outcome(&mut receiver, "a", "alpha");
            events.send(closed).unwrap();
            waiting.await
        };

        assert_eq!(
            asking.as_deref(),
            Some("Session alpha is asking the person: Name it (text). answer_question answers it.")
        );
        assert_eq!(gone.as_deref(), Some("Session alpha was closed."));
    }

    #[tokio::test]
    async fn a_wait_that_falls_behind_the_events_answers_from_where_the_session_stands() {
        let fixture = fixture();
        let target = fixture.start().await;
        let (events, _) = broadcast::channel(1);

        let idle = fixture
            .daemon
            .outcome(&mut lagging(&events), &target, "alpha")
            .await;
        let gone = fixture
            .daemon
            .outcome(&mut lagging(&events), "gone", "beta")
            .await;

        assert_eq!(idle.as_deref(), Some("Session alpha is idle."));
        assert_eq!(gone.as_deref(), Some("Session beta was closed."));
    }

    #[tokio::test]
    async fn a_held_notice_that_falls_behind_the_events_goes_out_once_its_waiter_is_gone() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let waiter = working(&fixture, &mut events).await;
        let (hand, _) = broadcast::channel(1);
        let mut behind = hand.subscribe();

        let gone = async {
            fixture.daemon.live.lock().await.remove(&waiter);
            for _ in 0..3 {
                hand.send(json!({"session_id": "other", "pi": {"type": "turn_start"}}))
                    .unwrap();
            }
        };
        let (held, ()) = tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(fixture.daemon.held(&mut behind, &waiter), gone)
        })
        .await
        .expect("the hold never ended");

        assert!(held);
    }

    fn lagging(events: &broadcast::Sender<Value>) -> broadcast::Receiver<Value> {
        let behind = events.subscribe();
        for _ in 0..3 {
            events
                .send(json!({"session_id": "other", "pi": {"type": "turn_start"}}))
                .unwrap();
        }
        behind
    }

    #[tokio::test]
    async fn waiting_on_a_sleeping_session_answers_that_it_sleeps() {
        let fixture = fixture();
        let waiter = fixture.start().await;
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;

        let reply = peer(
            &fixture,
            json!({"type": "wait", "from": waiter, "session_name": to}),
        )
        .await;

        assert_eq!(
            reply,
            json!({"text": format!("{to} is asleep: it does nothing until a message wakes it.")})
        );
    }

    #[tokio::test]
    async fn stopping_or_closing_a_sleeping_session_leaves_it_asleep() {
        let fixture = fixture();
        write_stored(&fixture);
        let to = agent_name(&fixture, "stored").await;

        let stopped = peer(&fixture, json!({"type": "stop", "session_name": to})).await;
        let closed = peer(&fixture, json!({"type": "close", "session_name": to})).await;

        assert_eq!(
            stopped,
            json!({"text": format!("{to} is asleep; there is nothing to stop.")})
        );
        assert_eq!(
            closed,
            json!({"text": format!("{to} is asleep already; there is nothing to close.")})
        );
        assert!(fixture.daemon.live.lock().await.get("stored").is_none());
    }

    #[tokio::test]
    async fn closing_a_session_that_asks_a_question_is_refused() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (target, _) = dialog(&fixture, &mut events, "ask").await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "close", "session_name": to})).await;

        assert_eq!(
            reply,
            json!({"error": format!("{to} is asking a question; finish or stop it first")})
        );
    }

    #[tokio::test]
    async fn peeking_at_a_session_that_has_said_nothing_yet_shows_it_live() {
        let fixture = fixture();
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(&fixture, json!({"type": "peek", "session_name": to})).await;

        let text = reply["text"].as_str().unwrap();
        assert!(text.starts_with(&format!("{to} · Untitled · ")), "{text}");
        assert!(text.ends_with("\nidle\n\nNothing said yet."), "{text}");
    }

    #[tokio::test]
    async fn answering_a_question_for_the_person_lets_the_session_go_on() {
        let fixture = fixture();
        let mut events = fixture.daemon.subscribe();
        let (target, _) = dialog(&fixture, &mut events, "ask").await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(
            &fixture,
            json!({"type": "answer", "session_name": to, "answer": "b"}),
        )
        .await;
        let delta = next_event(&mut events, pi_event("message_update")).await;

        assert_eq!(
            reply,
            json!({"text": format!("Answered {to}'s question; it carries on.")})
        );
        assert_eq!(reply_text(&delta), "echo: b");
    }

    #[tokio::test]
    async fn answering_a_session_that_asks_nothing_says_so() {
        let fixture = fixture();
        let target = fixture.start().await;
        let to = agent_name(&fixture, &target).await;

        let reply = peer(
            &fixture,
            json!({"type": "answer", "session_name": to, "cancel": true}),
        )
        .await;

        assert_eq!(
            reply,
            json!({"error": format!("{to} is not asking anything")})
        );
    }
}
