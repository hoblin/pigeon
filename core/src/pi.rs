use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, Command};
use tokio::sync::{Mutex, broadcast, oneshot};
use tokio::task::JoinHandle;

use crate::images;
use crate::live::Live;
use crate::protocol::{event, object};

const DIALOGS: [&str; 4] = ["select", "confirm", "input", "editor"];
const DIALOG_TIMEOUT: Duration = Duration::from_secs(15 * 60);
const CLOSE_TIMEOUT: Duration = Duration::from_secs(10);

pub fn is_dialog(record: &Value) -> bool {
    record["type"] == "extension_ui_request"
        && DIALOGS.contains(&record["method"].as_str().unwrap_or_default())
}

pub struct Pi {
    pub id: String,
    pub cwd: PathBuf,
    pub name: Option<String>,
    input: Mutex<Option<Box<dyn AsyncWrite + Send + Unpin>>>,
    pending: std::sync::Mutex<HashMap<String, oneshot::Sender<Value>>>,
    live: std::sync::Mutex<Live>,
    next: AtomicU64,
    closing: AtomicBool,
    retired: AtomicBool,
    child: Option<Mutex<Child>>,
    events: broadcast::Sender<Value>,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename = "session")]
pub struct Header {
    pub id: String,
    pub cwd: PathBuf,
    pub name: Option<String>,
}

pub struct Launch<'a> {
    pub binary: &'a Path,
    pub session_dir: Option<&'a Path>,
    pub socket: &'a Path,
    pub cwd: &'a Path,
    pub id: &'a str,
    pub name: Option<String>,
    pub resume: Option<&'a Path>,
}

impl Pi {
    pub fn spawn(
        launch: Launch,
        events: broadcast::Sender<Value>,
    ) -> Result<(Arc<Self>, JoinHandle<()>)> {
        let mut command = Command::new(launch.binary);
        command.args(["--mode", "rpc"]);
        match launch.resume {
            Some(path) => command.arg("--session").arg(path),
            None => command.args(["--session-id", launch.id]),
        };
        if let Some(session_dir) = launch.session_dir {
            command.env("PI_CODING_AGENT_SESSION_DIR", session_dir);
        }
        let mut child = command
            .env("PIGEON_SOCKET", launch.socket)
            .current_dir(launch.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .with_context(|| format!("starting pi in {}", launch.cwd.display()))?;
        let stdin = child.stdin.take().context("pi has no stdin")?;
        let stdout = child.stdout.take().context("pi has no stdout")?;
        let pi = Self::new(
            launch.id.into(),
            launch.cwd.into(),
            launch.name,
            Box::new(stdin),
            Some(child),
            events,
        );
        Ok(pi.run(BufReader::new(stdout).lines()))
    }

    pub fn attach(
        header: Header,
        lines: Lines<impl AsyncBufRead + Send + Unpin + 'static>,
        output: impl AsyncWrite + Send + Unpin + 'static,
        events: broadcast::Sender<Value>,
    ) -> (Arc<Self>, JoinHandle<()>) {
        let pi = Self::new(
            header.id,
            header.cwd,
            header.name,
            Box::new(output),
            None,
            events,
        );
        pi.run(lines)
    }

    fn new(
        id: String,
        cwd: PathBuf,
        name: Option<String>,
        input: Box<dyn AsyncWrite + Send + Unpin>,
        child: Option<Child>,
        events: broadcast::Sender<Value>,
    ) -> Self {
        Self {
            id,
            cwd,
            name,
            input: Mutex::new(Some(input)),
            pending: Default::default(),
            live: Default::default(),
            next: AtomicU64::new(1),
            closing: AtomicBool::new(false),
            retired: AtomicBool::new(false),
            child: child.map(Mutex::new),
            events,
        }
    }

    fn run(
        self,
        lines: Lines<impl AsyncBufRead + Send + Unpin + 'static>,
    ) -> (Arc<Self>, JoinHandle<()>) {
        let pi = Arc::new(self);
        let reader = tokio::spawn(pi.clone().read(lines));
        (pi, reader)
    }

    pub fn terminal(&self) -> bool {
        self.child.is_none()
    }

    pub fn live(&self) -> Map<String, Value> {
        self.live.lock().unwrap().snapshot()
    }

    pub fn peek<T>(&self, look: impl FnOnce(&Live) -> T) -> T {
        look(&self.live.lock().unwrap())
    }

    pub fn activity(&self) -> (bool, Vec<Value>) {
        let live = self.live.lock().unwrap();
        let dialogs = live.dialogs.iter().map(|dialog| dialog["id"].clone());
        (live.working, dialogs.collect())
    }

    pub async fn answer(&self, dialog_id: &str, answer: Map<String, Value>) -> Result<()> {
        if !self.dismiss(dialog_id) {
            bail!("no open dialog {dialog_id}");
        }
        let mut response = json!({"type": "extension_ui_response", "id": dialog_id});
        response.as_object_mut().unwrap().extend(answer);
        self.send(&response).await
    }

    pub async fn cancel_dialogs(&self) {
        let dialogs = self.live.lock().unwrap().dialogs.clone();
        for dialog in dialogs {
            if let Some(dialog_id) = dialog["id"].as_str() {
                self.answer(dialog_id, object(json!({"cancelled": true})))
                    .await
                    .ok();
            }
        }
    }

    fn dismiss(&self, dialog_id: &str) -> bool {
        let mut live = self.live.lock().unwrap();
        let before = live.dialogs.len();
        live.dialogs.retain(|dialog| dialog["id"] != dialog_id);
        let open = live.dialogs.len() < before;
        if open {
            self.events
                .send(event(
                    "dialog_closed",
                    object(json!({"session_id": self.id, "dialog_id": dialog_id})),
                ))
                .ok();
        }
        open
    }

    pub async fn request(&self, mut command: Value) -> Result<Value> {
        let id = self.next.fetch_add(1, Ordering::Relaxed).to_string();
        command["id"] = id.clone().into();
        let (sender, receiver) = oneshot::channel();
        self.pending.lock().unwrap().insert(id.clone(), sender);
        if let Err(error) = self.send(&command).await {
            self.pending.lock().unwrap().remove(&id);
            return Err(error);
        }
        let reply = receiver.await.map_err(|_| anyhow!("pi exited"))?;
        if reply["success"] == true {
            Ok(reply["data"].clone())
        } else {
            bail!(
                "{}",
                reply["error"].as_str().unwrap_or("pi refused the command")
            )
        }
    }

    pub async fn close(&self) -> Result<()> {
        let child = self
            .child
            .as_ref()
            .with_context(|| format!("session {} runs in a terminal", self.id))?;
        self.closing.store(true, Ordering::Relaxed);
        let orderly = async {
            self.input.lock().await.take();
            child.lock().await.wait().await
        };
        if tokio::time::timeout(CLOSE_TIMEOUT, orderly).await.is_err() {
            tracing::warn!("pi {} did not exit on a closed stdin; killing it", self.id);
            child.lock().await.kill().await.ok();
        }
        Ok(())
    }

    pub fn retire(&self) {
        self.retired.store(true, Ordering::Relaxed);
        self.pending.lock().unwrap().clear();
    }

    pub fn is_closing(&self) -> bool {
        self.closing.load(Ordering::Relaxed)
    }

    async fn send(&self, command: &Value) -> Result<()> {
        let mut line = command.to_string().into_bytes();
        line.push(b'\n');
        let mut input = self.input.lock().await;
        let input = input.as_mut().context("the session is closing")?;
        input.write_all(&line).await?;
        input.flush().await?;
        Ok(())
    }

    fn cancel_at_deadline(self: &Arc<Self>, dialog: &Value) {
        let Some(dialog_id) = dialog["id"].as_str().map(String::from) else {
            return;
        };
        let timeout = dialog["timeout"]
            .as_u64()
            .map_or(DIALOG_TIMEOUT, Duration::from_millis);
        let pi = Arc::downgrade(self);
        tokio::spawn(async move {
            tokio::time::sleep(timeout).await;
            if let Some(pi) = Weak::upgrade(&pi) {
                pi.answer(&dialog_id, object(json!({"cancelled": true})))
                    .await
                    .ok();
            }
        });
    }

    async fn read(self: Arc<Self>, mut lines: Lines<impl AsyncBufRead + Unpin>) {
        loop {
            let line = match lines.next_line().await {
                Ok(Some(_)) if self.retired.load(Ordering::Relaxed) => break,
                Ok(Some(line)) => line,
                Ok(None) => break,
                Err(error) => {
                    tracing::warn!("reading pi {}: {error}", self.id);
                    break;
                }
            };
            let Ok(mut record) = serde_json::from_str::<Value>(&line) else {
                tracing::warn!("pi {} wrote a line that is not JSON: {line}", self.id);
                continue;
            };
            if record["type"] == "response"
                && let Some(sender) = record["id"]
                    .as_str()
                    .and_then(|id| self.pending.lock().unwrap().remove(id))
            {
                sender.send(record).ok();
                continue;
            }
            if record["type"] == "extension_ui_closed" {
                self.dismiss(record["id"].as_str().unwrap_or_default());
                continue;
            }
            images::refer(&mut record);
            let dialog = is_dialog(&record);
            let mut live = self.live.lock().unwrap();
            if dialog {
                live.dialogs.push(record.clone());
            }
            let seq = live.record(&record);
            self.events
                .send(event(
                    "pi",
                    object(json!({"session_id": self.id, "seq": seq, "pi": record.clone()})),
                ))
                .ok();
            drop(live);
            if dialog && !self.terminal() {
                self.cancel_at_deadline(&record);
            }
        }
        self.pending.lock().unwrap().clear();
    }
}

#[cfg(test)]
mod tests {
    use tokio::io::{DuplexStream, duplex};

    use super::*;

    struct Wired {
        pi: Arc<Pi>,
        stdout: DuplexStream,
        stdin: Lines<BufReader<DuplexStream>>,
        events: broadcast::Receiver<Value>,
    }

    fn wired(child: Option<Child>) -> Wired {
        let (sender, events) = broadcast::channel(16);
        let (stdout, read_by_pigeond) = duplex(4096);
        let (written_by_pigeond, stdin) = duplex(4096);
        let pi = Pi::new(
            "s".into(),
            "/work".into(),
            None,
            Box::new(written_by_pigeond),
            child,
            sender,
        );
        let (pi, _) = pi.run(BufReader::new(read_by_pigeond).lines());
        Wired {
            pi,
            stdout,
            stdin: BufReader::new(stdin).lines(),
            events,
        }
    }

    fn child() -> Child {
        Command::new("sleep")
            .arg("3600")
            .kill_on_drop(true)
            .spawn()
            .unwrap()
    }

    impl Wired {
        async fn ask(&mut self, dialog: Value) {
            self.stdout
                .write_all(format!("{dialog}\n").as_bytes())
                .await
                .unwrap();
            tokio::time::timeout(Duration::from_secs(1), self.events.recv())
                .await
                .expect("pi never read the dialog")
                .unwrap();
        }

        fn open(&self) -> Vec<Value> {
            self.pi.activity().1
        }

        async fn cancelled_within(&mut self, wait: Duration) -> Value {
            let line = tokio::time::timeout(wait, self.stdin.next_line())
                .await
                .expect("pigeond cancelled nothing")
                .unwrap()
                .unwrap();
            serde_json::from_str(&line).unwrap()
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_dialog_nobody_answers_is_cancelled_at_its_own_timeout() {
        let mut wired = wired(Some(child()));
        wired
            .ask(json!({"type": "extension_ui_request", "id": "d1", "method": "select", "title": "Quick", "options": ["a", "b"], "timeout": 200}))
            .await;

        tokio::time::sleep(Duration::from_millis(190)).await;
        let open = wired.open();
        let cancel = wired.cancelled_within(Duration::from_millis(20)).await;

        assert_eq!(open, [json!("d1")]);
        assert_eq!(
            cancel,
            json!({"type": "extension_ui_response", "id": "d1", "cancelled": true})
        );
        assert!(wired.open().is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn a_dialog_with_no_timeout_of_its_own_is_cancelled_after_fifteen_minutes() {
        let mut wired = wired(Some(child()));
        wired
            .ask(json!({"type": "extension_ui_request", "id": "d1", "method": "confirm", "title": "Sure?"}))
            .await;

        tokio::time::sleep(Duration::from_secs(15 * 60 - 1)).await;
        let open = wired.open();
        let cancel = wired.cancelled_within(Duration::from_secs(2)).await;

        assert_eq!(open, [json!("d1")]);
        assert_eq!(cancel["cancelled"], true);
    }

    #[tokio::test(start_paused = true)]
    async fn a_dialog_asked_in_a_terminal_stays_open_past_its_timeout_for_the_terminal_to_answer() {
        let mut wired = wired(None);
        wired
            .ask(json!({"type": "extension_ui_request", "id": "d1", "method": "select", "title": "Quick", "options": ["a", "b"], "timeout": 200}))
            .await;

        tokio::time::sleep(Duration::from_secs(24 * 60 * 60)).await;

        assert_eq!(wired.open(), [json!("d1")]);
    }
}
