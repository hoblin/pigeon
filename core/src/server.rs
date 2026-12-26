use std::fs::Permissions;
use std::net::SocketAddr;
use std::os::unix::fs::{FileTypeExt, PermissionsExt};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result};
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::net::{TcpListener, TcpStream, UnixListener};
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server as handshake;
use tokio_tungstenite::tungstenite::http::{StatusCode, header};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;

use crate::daemon::Daemon;
use crate::protocol::Request;
use crate::tailnet::Tailnet;

const REPLIES_IN_FLIGHT: usize = 64;
const ACCEPT_RETRY: Duration = Duration::from_millis(100);

pub async fn serve(listener: TcpListener, tailnet: Arc<Tailnet>, daemon: Arc<Daemon>) {
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(error) => {
                tracing::warn!("accepting a connection: {error}");
                tokio::time::sleep(ACCEPT_RETRY).await;
                continue;
            }
        };
        let tailnet = tailnet.clone();
        let daemon = daemon.clone();
        tokio::spawn(async move {
            if !tailnet.admits(peer.ip()).await {
                tracing::warn!("refused {peer}");
                return;
            }
            if let Err(error) = connection(stream, peer, daemon).await {
                tracing::info!("{peer}: {error:#}");
            }
        });
    }
}

pub fn listen_for_terminals(socket: &Path) -> Result<UnixListener> {
    if std::fs::symlink_metadata(socket).is_ok_and(|found| found.file_type().is_socket()) {
        std::fs::remove_file(socket)?;
    }
    let listener =
        UnixListener::bind(socket).with_context(|| format!("listening on {}", socket.display()))?;
    std::fs::set_permissions(socket, Permissions::from_mode(0o600))?;
    Ok(listener)
}

pub async fn bridge(listener: UnixListener, daemon: Arc<Daemon>) {
    loop {
        let stream = match listener.accept().await {
            Ok((stream, _)) => stream,
            Err(error) => {
                tracing::warn!("accepting a terminal: {error}");
                tokio::time::sleep(ACCEPT_RETRY).await;
                continue;
            }
        };
        let daemon = daemon.clone();
        tokio::spawn(async move {
            if let Err(error) = daemon.attach(stream).await {
                tracing::info!("terminal: {error:#}");
            }
        });
    }
}

#[allow(clippy::result_large_err)]
fn refuse_browsers(
    request: &handshake::Request,
    response: handshake::Response,
) -> Result<handshake::Response, handshake::ErrorResponse> {
    if request.headers().contains_key(header::ORIGIN) {
        let mut refusal = handshake::ErrorResponse::new(Some("browsers are not served".into()));
        *refusal.status_mut() = StatusCode::FORBIDDEN;
        return Err(refusal);
    }
    Ok(response)
}

async fn connection(stream: TcpStream, peer: SocketAddr, daemon: Arc<Daemon>) -> Result<()> {
    let config = WebSocketConfig::default().max_frame_size(None);
    let mut socket =
        tokio_tungstenite::accept_hdr_async_with_config(stream, refuse_browsers, Some(config))
            .await?;
    tracing::info!("{peer} connected");
    let mut events = daemon.subscribe();
    let (replies, mut outgoing) = mpsc::channel::<Value>(REPLIES_IN_FLIGHT);
    loop {
        tokio::select! {
            incoming = socket.next() => match incoming {
                Some(Ok(Message::Text(text))) => match Request::parse(&text) {
                    Ok(request) => {
                        let daemon = daemon.clone();
                        let replies = replies.clone();
                        tokio::spawn(async move {
                            replies.send(daemon.handle(request).await).await.ok();
                        });
                    }
                    Err(reply) => socket.send(Message::text(reply.to_string())).await?,
                },
                Some(Ok(Message::Close(_))) | None => {
                    socket.close(None).await.ok();
                    break;
                }
                Some(Ok(_)) => {}
                Some(Err(error)) => return Err(error.into()),
            },
            Some(reply) = outgoing.recv() => socket.send(Message::text(reply.to_string())).await?,
            event = events.recv() => match event {
                Ok(event) => socket.send(Message::text(event.to_string())).await?,
                Err(broadcast::error::RecvError::Lagged(missed)) => {
                    anyhow::bail!("fell {missed} events behind")
                }
                Err(broadcast::error::RecvError::Closed) => break,
            },
        }
    }
    tracing::info!("{peer} disconnected");
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use serde_json::json;
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::{MaybeTlsStream, WebSocketStream};

    use super::*;
    use crate::{daemon, stt, tailnet};

    type Client = WebSocketStream<MaybeTlsStream<TcpStream>>;

    async fn listening(user: u64) -> (String, tempfile::TempDir, tempfile::TempDir) {
        let (url, sessions, project, _) = serving(user).await;
        (url, sessions, project)
    }

    async fn serving(user: u64) -> (String, tempfile::TempDir, tempfile::TempDir, Arc<Daemon>) {
        let sessions = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}", listener.local_addr().unwrap());
        let tailnet = Arc::new(Tailnet {
            binary: tailnet::tests::stand_in(),
            user,
            name: "desktop".into(),
        });
        let daemon = Arc::new(
            Daemon::new(
                daemon::tests::stand_in(),
                Some(PathBuf::from(sessions.path())),
                sessions.path().join("pigeon.sock"),
                daemon::tests::trash(),
                stt::tests::unreachable(),
            )
            .unwrap(),
        );
        let terminals = UnixListener::bind(sessions.path().join("pigeon.sock")).unwrap();
        tokio::spawn(bridge(terminals, daemon.clone()));
        tokio::spawn(serve(listener, tailnet, daemon.clone()));
        (url, sessions, project, daemon)
    }

    async fn call(client: &mut Client, request: Value) -> Value {
        client
            .send(Message::text(request.to_string()))
            .await
            .unwrap();
        receive(client, |message| message["id"] == request["id"]).await
    }

    async fn receive(client: &mut Client, wanted: impl Fn(&Value) -> bool) -> Value {
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let Some(Ok(Message::Text(text))) = client.next().await else {
                    panic!("the connection ended");
                };
                let message: Value = serde_json::from_str(&text).unwrap();
                if wanted(&message) {
                    return message;
                }
            }
        })
        .await
        .expect("the message never came")
    }

    #[tokio::test]
    async fn a_device_of_the_owner_drives_a_session_and_reads_it_back_after_reconnecting() {
        let (url, _sessions, project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();

        let started = call(
            &mut client,
            json!({"id": 1, "cmd": "start", "cwd": project.path()}),
        )
        .await;
        let id = started["session"]["id"].clone();
        let prompt = json!({"id": 2, "cmd": "prompt", "session_id": id, "text": "hello"});
        client
            .send(Message::text(prompt.to_string()))
            .await
            .unwrap();
        let settled = receive(&mut client, |message| {
            message["pi"]["type"] == "agent_settled"
        })
        .await;
        client.close(None).await.unwrap();

        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let history = call(
            &mut client,
            json!({"id": 3, "cmd": "history", "session_id": id}),
        )
        .await;

        assert_eq!(settled["event"], "pi");
        assert_eq!(settled["session_id"], id);
        assert_eq!(history["messages"][1]["content"][0]["text"], "echo: hello");
    }

    #[tokio::test]
    async fn a_device_that_stops_reading_while_pi_streams_is_disconnected_rather_than_skipped_ahead()
     {
        let (url, _sessions, project, daemon) = serving(1).await;
        let mut events = daemon.subscribe();
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let started = call(
            &mut client,
            json!({"id": 1, "cmd": "start", "cwd": project.path()}),
        )
        .await;
        let prompt = json!({"id": 2, "cmd": "prompt", "session_id": started["session"]["id"], "text": "stream long"});
        client
            .send(Message::text(prompt.to_string()))
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                match events.recv().await {
                    Ok(event) if event["pi"]["type"] == "agent_settled" => break,
                    Err(broadcast::error::RecvError::Closed) => panic!("pigeond stopped"),
                    _ => {}
                }
            }
        })
        .await
        .expect("pi never finished streaming");

        let drained = tokio::time::timeout(Duration::from_secs(10), async {
            while let Some(Ok(_)) = client.next().await {}
        })
        .await;

        assert!(drained.is_ok(), "the connection stayed open");
    }

    #[tokio::test]
    async fn a_dialog_still_waiting_is_answered_from_a_device_that_reconnected() {
        let (url, _sessions, project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let started = call(
            &mut client,
            json!({"id": 1, "cmd": "start", "cwd": project.path()}),
        )
        .await;
        let id = started["session"]["id"].clone();
        let prompt = json!({"id": 2, "cmd": "prompt", "session_id": id, "text": "ask"});
        client
            .send(Message::text(prompt.to_string()))
            .await
            .unwrap();
        receive(&mut client, |message| message["pi"]["method"] == "select").await;
        client.close(None).await.unwrap();

        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let history = call(
            &mut client,
            json!({"id": 3, "cmd": "history", "session_id": id}),
        )
        .await;
        let dialog = history["dialogs"][0]["id"].clone();
        let answer =
            json!({"id": 4, "cmd": "answer", "session_id": id, "dialog_id": dialog, "value": "a"});
        client
            .send(Message::text(answer.to_string()))
            .await
            .unwrap();
        let answered =
            |message: &Value| message["id"] == 4 || message["pi"]["type"] == "message_update";
        let first = receive(&mut client, answered).await;
        let second = receive(&mut client, answered).await;
        let (answer, delta) = if first["id"] == 4 {
            (first, second)
        } else {
            (second, first)
        };

        assert_eq!(history["dialogs"][0]["title"], "Pick one");
        assert_eq!(answer["ok"], true, "{answer}");
        assert_eq!(delta["pi"]["assistantMessageEvent"]["delta"], "echo: a");
    }

    #[tokio::test]
    async fn a_malformed_request_gets_an_error_reply() {
        let (url, _sessions, _project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();

        let reply = call(&mut client, json!({"id": 1, "cmd": "fly"})).await;

        assert_eq!(reply["ok"], false);
    }

    #[tokio::test]
    async fn a_request_too_large_for_one_default_websocket_frame_is_still_answered() {
        let (url, _sessions, _project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();

        let reply = call(
            &mut client,
            json!({"id": 1, "cmd": "sessions", "padding": "x".repeat(20 << 20)}),
        )
        .await;

        assert_eq!(reply["ok"], true, "{reply}");
    }

    #[tokio::test]
    async fn a_device_of_anyone_else_is_refused() {
        let (url, _sessions, _project) = listening(2).await;

        assert!(tokio_tungstenite::connect_async(&url).await.is_err());
    }

    #[tokio::test]
    async fn a_browser_page_on_an_owner_device_is_refused() {
        let (url, _sessions, _project) = listening(1).await;
        let mut request = url.into_client_request().unwrap();
        request
            .headers_mut()
            .insert(header::ORIGIN, "https://evil.example".parse().unwrap());

        let refusal = tokio_tungstenite::connect_async(request).await.unwrap_err();

        assert!(refusal.to_string().contains("403"), "{refusal}");
    }

    async fn in_a_terminal(
        client: &mut Client,
        sessions: &tempfile::TempDir,
        project: &tempfile::TempDir,
    ) -> (tokio::process::Child, Value) {
        let terminal = tokio::process::Command::new(daemon::tests::stand_in())
            .arg("--bridge")
            .arg(sessions.path().join("pigeon.sock"))
            .args(["--session-id", "tui"])
            .current_dir(project.path())
            .env("PI_CODING_AGENT_SESSION_DIR", sessions.path())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let listed = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let listed = call(client, json!({"id": 1, "cmd": "sessions"})).await;
                if listed["directories"][0]["sessions"][0]["terminal"] == true {
                    return listed;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await
        .expect("the terminal never joined");
        (terminal, listed)
    }

    async fn daemon_session(url: &str, project: &tempfile::TempDir) -> Value {
        let (mut client, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        let started = call(
            &mut client,
            json!({"id": 1, "cmd": "start", "cwd": project.path()}),
        )
        .await;
        started["session"]["id"].clone()
    }

    async fn reconnected(
        url: &str,
        session_id: &Value,
        steps: &[(&str, &str)],
        until: impl Fn(&Value) -> bool,
    ) -> (Value, Value) {
        let (mut stayed, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        for (n, (cmd, text)) in steps.iter().enumerate() {
            let step = json!({"id": 10 + n, "cmd": cmd, "session_id": session_id, "text": text});
            stayed.send(Message::text(step.to_string())).await.unwrap();
        }
        let last = receive(&mut stayed, until).await;
        let (mut back, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        let history = call(
            &mut back,
            json!({"id": 1, "cmd": "history", "session_id": session_id}),
        )
        .await;
        (history, last)
    }

    async fn assert_reply_so_far(url: &str, session_id: &Value) {
        let (history, last) = reconnected(url, session_id, &[("prompt", "wait")], |message| {
            message["pi"]["type"] == "message_update"
        })
        .await;

        assert_eq!(history["seq"], last["seq"], "{history}");
        assert_eq!(history["draft"]["role"], "assistant");
        assert_eq!(
            history["draft"]["content"],
            json!([{"type": "text", "text": "Waiting"}])
        );
        assert_eq!(history["messages"].as_array().unwrap().len(), 1);
    }

    async fn assert_running_tool_and_queued_steer(url: &str, session_id: &Value) {
        let (history, last) = reconnected(
            url,
            session_id,
            &[("prompt", "run a tool"), ("steer", "this instead")],
            |message| message["pi"]["type"] == "queue_update",
        )
        .await;

        assert_eq!(history["seq"], last["seq"], "{history}");
        assert_eq!(history["draft"], Value::Null);
        assert_eq!(history["running"][0]["toolCallId"], "call-1");
        assert_eq!(
            history["running"][0]["partialResult"]["content"][0]["text"],
            "half way"
        );
        assert_eq!(history["steering"], json!(["this instead"]));
        assert_eq!(history["followUp"], json!([]));
        assert_eq!(history["messages"][1]["stopReason"], "toolUse");
    }

    async fn collect(client: &mut Client, until: impl Fn(&Value) -> bool) -> Vec<Value> {
        let mut seen = Vec::new();
        loop {
            let message = receive(client, |_| true).await;
            let done = until(&message);
            seen.push(message);
            if done {
                return seen;
            }
        }
    }

    fn replayed(history: &Value, events: &[Value]) -> (Vec<Value>, Value) {
        let mut messages = history["messages"].as_array().unwrap().clone();
        let mut draft = history["draft"].clone();
        for event in events
            .iter()
            .filter(|event| event["seq"].as_u64() > history["seq"].as_u64())
        {
            let pi = &event["pi"];
            match pi["type"].as_str().unwrap() {
                "message_update" => {
                    let text = format!(
                        "{}{}",
                        draft["content"][0]["text"].as_str().unwrap(),
                        pi["assistantMessageEvent"]["delta"].as_str().unwrap()
                    );
                    draft["content"][0]["text"] = text.into();
                }
                "message_end" => {
                    if !messages.contains(&pi["message"]) {
                        messages.push(pi["message"].clone());
                    }
                    draft = Value::Null;
                }
                _ => {}
            }
        }
        (messages, draft)
    }

    #[tokio::test]
    async fn events_that_arrive_while_history_is_read_replay_on_top_of_it_into_what_the_phone_that_stayed_holds()
     {
        let (url, _sessions, project) = listening(1).await;
        let id = daemon_session(&url, &project).await;
        let (mut stayed, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let prompt =
            json!({"id": 2, "cmd": "prompt", "session_id": id, "text": "finish when read"});
        stayed
            .send(Message::text(prompt.to_string()))
            .await
            .unwrap();
        let mut events = collect(&mut stayed, |message| {
            message["pi"]["type"] == "message_update"
        })
        .await;

        let (mut back, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let history = call(
            &mut back,
            json!({"id": 3, "cmd": "history", "session_id": id}),
        )
        .await;
        events.extend(
            collect(&mut stayed, |message| {
                message["pi"]["type"] == "agent_settled"
            })
            .await,
        );
        let settled = call(
            &mut back,
            json!({"id": 4, "cmd": "history", "session_id": id}),
        )
        .await;
        let (messages, draft) = replayed(&history, &events);

        assert_eq!(history["draft"]["content"][0]["text"], "Half", "{history}");
        assert_eq!(messages, settled["messages"].as_array().unwrap().clone());
        assert_eq!(messages.last().unwrap()["content"][0]["text"], "Half done");
        assert_eq!(draft, Value::Null);
    }

    #[tokio::test]
    async fn a_phone_that_reconnects_mid_reply_gets_the_reply_so_far() {
        let (url, _sessions, project) = listening(1).await;
        let id = daemon_session(&url, &project).await;

        assert_reply_so_far(&url, &id).await;
    }

    #[tokio::test]
    async fn a_phone_that_reconnects_mid_tool_gets_the_running_tool_and_the_queued_steer() {
        let (url, _sessions, project) = listening(1).await;
        let id = daemon_session(&url, &project).await;

        assert_running_tool_and_queued_steer(&url, &id).await;
    }

    #[tokio::test]
    async fn a_phone_that_reconnects_to_a_terminal_mid_reply_gets_the_reply_so_far() {
        let (url, sessions, project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let (_terminal, _) = in_a_terminal(&mut client, &sessions, &project).await;

        assert_reply_so_far(&url, &json!("tui")).await;
    }

    #[tokio::test]
    async fn a_phone_that_reconnects_to_a_terminal_mid_tool_gets_the_running_tool_and_the_queued_steer()
     {
        let (url, sessions, project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let (_terminal, _) = in_a_terminal(&mut client, &sessions, &project).await;

        assert_running_tool_and_queued_steer(&url, &json!("tui")).await;
    }

    #[tokio::test]
    async fn the_phone_drives_a_pi_that_runs_in_a_terminal() {
        let (url, sessions, project) = listening(1).await;
        let (mut client, _) = tokio_tungstenite::connect_async(&url).await.unwrap();
        let (_terminal, listed) = in_a_terminal(&mut client, &sessions, &project).await;

        client
            .send(Message::text(
                json!({"id": 2, "cmd": "prompt", "session_id": "tui", "text": "hello"}).to_string(),
            ))
            .await
            .unwrap();
        let reply = receive(&mut client, |message| {
            message["pi"]["type"] == "message_end"
                && message["pi"]["message"]["role"] == "assistant"
        })
        .await;

        assert_eq!(listed["directories"][0]["sessions"][0]["terminal"], true);
        assert_eq!(reply["pi"]["message"]["content"][0]["text"], "echo: hello");
    }

    #[tokio::test]
    async fn the_terminal_socket_replaces_one_an_earlier_pigeond_left() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("pigeon.sock");
        drop(std::os::unix::net::UnixListener::bind(&socket).unwrap());

        let listener = listen_for_terminals(&socket);

        assert!(listener.is_ok(), "{:?}", listener.err());
    }

    #[tokio::test]
    async fn the_terminal_socket_never_replaces_a_file_that_is_not_a_socket() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("session.jsonl");
        std::fs::write(&path, "kept").unwrap();

        let listener = listen_for_terminals(&path);

        assert!(listener.is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "kept");
    }

    #[tokio::test]
    async fn only_its_own_user_may_open_the_terminal_socket() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("pigeon.sock");

        let _listener = listen_for_terminals(&socket).unwrap();

        let mode = std::fs::metadata(&socket).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
}
