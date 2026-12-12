//! Authenticated remote TUI control bridge.
use std::{path::PathBuf, time::Duration};

use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, bytes::Bytes, http, read_body,
};
use noko_tui::bridge::{HostCommand, HostEvent, UiBridge, channel};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use url::Url;

struct Remote {
    endpoint: Url,
    token: String,
    client: HttpxClient,
    cancel: CancellationToken,
}

impl Remote {
    async fn snapshot(&self) -> Result<HostEvent, String> {
        Ok(noko_tui::bridge::snapshot_from_results([
            self.request("tui.drones", Value::Null).await,
            self.request("tui.tasks", Value::Null).await,
            self.request("tui.workflows", Value::Null).await,
            self.request("tui.monitor", Value::Null).await,
            self.request("tui.plugins", Value::Null).await,
            self.request("tui.settings", Value::Null).await,
        ]))
    }

    async fn request(&self, op: &str, args: Value) -> Result<Value, String> {
        let mut body = json!({"op": op, "args": args});
        body.sort_all_objects();
        let request = http::Request::builder()
            .method("POST")
            .uri(self.endpoint.as_str())
            .header("authorization", format!("Bearer {}", self.token))
            .header("content-type", "application/json")
            .body(Bytes::from(body.to_string()))
            .map_err(|_| "invalid remote request")?;
        let response = self
            .client
            .execute(request, &self.cancel)
            .await
            .map_err(|_| "remote request failed")?;
        let status = response.status();
        let body = read_body(response, 8 * 1024 * 1024)
            .await
            .map_err(|_| "invalid remote response")?;
        if !status.is_success() {
            return Err(format!("remote host returned HTTP {status}"));
        }
        let response: Value =
            serde_json::from_slice(&body).map_err(|_| "invalid remote response")?;
        if response.get("ok").and_then(Value::as_bool) == Some(true) {
            Ok(response.get("result").cloned().unwrap_or(Value::Null))
        } else {
            Err(response
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("invalid remote response")
                .to_owned())
        }
    }
}

pub(super) async fn connect(
    url: Url,
    token_file: PathBuf,
    cancel: CancellationToken,
) -> Result<(UiBridge, tokio::task::JoinHandle<()>), String> {
    let token = tokio::fs::read_to_string(token_file)
        .await
        .map_err(|_| "cannot read auth token file")?;
    let token = token.trim();
    if token.is_empty() || token.contains(['\r', '\n']) {
        return Err("invalid auth token".into());
    }
    let mut endpoint = url;
    let path = format!(
        "{}/api/v1/tui/control",
        endpoint.path().trim_end_matches('/')
    );
    endpoint.set_path(&path);
    let remote = Remote {
        endpoint,
        token: token.to_owned(),
        client: HttpxClient::new(ClientOptions {
            timeout: Some(Duration::from_secs(5)),
            redirect: RedirectPolicy::RefuseRedirects,
            ..Default::default()
        }),
        cancel,
    };
    let initial = remote.snapshot().await?;
    let (ui, mut host) = channel();
    host.events.send_replace(initial);
    let worker = tokio::spawn(async move {
        let mut refresh = tokio::time::interval_at(
            tokio::time::Instant::now() + Duration::from_secs(2),
            Duration::from_secs(2),
        );
        loop {
            tokio::select! {
                () = remote.cancel.cancelled() => break,
                command = host.commands.recv() => {
                    let request = match command {
                        None => break,
                        Some(HostCommand::Refresh) => None,
                        Some(HostCommand::CancelDrone { drone_id }) => Some(("tui.cancel_drone", json!({"drone_id": drone_id}))),
                        Some(HostCommand::Answer { drone_id, request_id, option }) => Some(("tui.answer", json!({"drone_id": drone_id, "request_id": request_id, "option": option}))),
                        Some(HostCommand::Approve { proposal_id, decision }) => Some(("tui.approve", json!({"proposal_id": proposal_id, "decision": decision}))),
                        Some(HostCommand::ManualControl(request)) => Some(("tui.manual_control", serde_json::to_value(request).expect("manual request serializes"))),
                        Some(HostCommand::Task(request)) => Some(("tui.task", serde_json::to_value(request).expect("task request serializes"))),
                        Some(HostCommand::Settings(request)) => Some(("tui.settings_change", serde_json::to_value(request).expect("settings request serializes"))),
                        Some(HostCommand::Plugin(request)) => Some(("tui.plugin", serde_json::to_value(request).expect("plugin request serializes"))),
                        Some(HostCommand::SetSandboxCeiling(policy)) => Some(("tui.set_sandbox_ceiling", serde_json::to_value(policy).expect("sandbox policy serializes"))),
                        Some(HostCommand::Handoff { thread_ref, target }) => Some(("tui.handoff", json!({"thread_ref": thread_ref, "target": target}))),
                    };
                    if let Some((op, args)) = request {
                        let result = remote.request(op, args).await.map(|_| "control requested".to_owned());
                        host.events.send_replace(HostEvent::ControlResult(result));
                        continue;
                    }
                }
                _ = refresh.tick() => {}
            }
            let event = match remote.snapshot().await {
                Ok(snapshot) => snapshot,
                Err(_) => HostEvent::Disconnected("host refresh failed".into()),
            };
            host.events.send_replace(event);
        }
    });
    Ok((ui, worker))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        Router,
        body::Bytes,
        extract::State,
        http::{HeaderMap, StatusCode},
        routing::post,
    };
    use std::sync::{Arc, Mutex};

    async fn handler(
        State(seen): State<Arc<Mutex<Vec<Value>>>>,
        headers: HeaderMap,
        body: Bytes,
    ) -> (StatusCode, String) {
        if headers.get("authorization").and_then(|v| v.to_str().ok())
            != Some("Bearer synthetic-token")
        {
            return (
                StatusCode::UNAUTHORIZED,
                json!({"error":"unauthorized"}).to_string(),
            );
        }
        let body: Value = serde_json::from_slice(&body).unwrap();
        seen.lock().unwrap().push(body.clone());
        if body["op"] == "tui.monitor" {
            return (
                StatusCode::OK,
                json!({"ok":false,"error":"monitor unavailable"}).to_string(),
            );
        }
        if body["op"] == "tui.task" || body["op"] == "tui.settings_change" {
            return (
                StatusCode::OK,
                json!({"ok": false, "error": "host rejected"}).to_string(),
            );
        }
        let result = match body["op"].as_str() {
            Some("tui.drones") => json!([{"id": "one"}]),
            Some("tui.tasks") => json!([]),
            Some("tui.workflows") => json!([{ "id": "remote-workflow", "digest": "abc" }]),
            Some("tui.plugins") => {
                json!([{ "id": "synthetic-plugin", "name": "Remote plugin", "enabled": true }])
            }
            Some("tui.settings") => {
                let temp = tempfile::tempdir().unwrap();
                let root = temp.path().canonicalize().unwrap();
                std::fs::create_dir_all(root.join("profiles/remote-profile")).unwrap();
                crate::composition::instances::profile::activate(&root, "remote-profile").unwrap();
                crate::composition::instances::tui_snapshot::settings(&root).unwrap()
            }
            _ => Value::Null,
        };
        (
            StatusCode::OK,
            json!({"ok": true, "result": result}).to_string(),
        )
    }

    #[tokio::test]
    async fn remote_bridge_authenticates_and_dispatches() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let shutdown = CancellationToken::new();
        let stop = shutdown.clone();
        let app = Router::new()
            .route("/api/v1/tui/control", post(handler))
            .with_state(seen.clone());
        let server = tokio::spawn(async move {
            axum::serve(listener, app)
                .with_graceful_shutdown(stop.cancelled_owned())
                .await
                .unwrap()
        });
        let dir = tempfile::tempdir().unwrap();
        let token = dir.path().join("token");
        std::fs::write(&token, "synthetic-token").unwrap();
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect(
            Url::parse(&format!("http://{address}")).unwrap(),
            token,
            cancel.clone(),
        )
        .await
        .unwrap();
        assert!(
            matches!(ui.latest(), HostEvent::Snapshot { drones: value, unavailable, .. } if value[0]["id"] == "one" && unavailable.contains(&"monitors".to_owned()))
        );
        ui.try_send(HostCommand::CancelDrone {
            drone_id: "test-drone".into(),
        })
        .unwrap();
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if matches!(ui.latest(), HostEvent::ControlResult(Ok(_))) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        assert_eq!(
            seen.lock().unwrap()[6],
            json!({"op":"tui.cancel_drone", "args":{"drone_id":"test-drone"}})
        );
        cancel.cancel();
        worker.await.unwrap();
        shutdown.cancel();
        server.await.unwrap();
    }

    #[tokio::test]
    async fn remote_round_trips_rejections_and_renders_host_settings() {
        use noko_app_core::tui_bridge::{SettingsRequest, TaskRequest};

        let seen = Arc::new(Mutex::new(Vec::new()));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let shutdown = CancellationToken::new();
        let stop = shutdown.clone();
        let app = Router::new()
            .route("/api/v1/tui/control", post(handler))
            .with_state(seen.clone());
        let server = tokio::spawn(async move {
            axum::serve(listener, app)
                .with_graceful_shutdown(stop.cancelled_owned())
                .await
                .unwrap();
        });
        let dir = tempfile::tempdir().unwrap();
        let token = dir.path().join("token");
        std::fs::write(&token, "synthetic-token").unwrap();
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect(
            Url::parse(&format!("http://{address}")).unwrap(),
            token,
            cancel.clone(),
        )
        .await
        .unwrap();
        for (index, command) in [
            HostCommand::Task(TaskRequest::Cancel {
                task_id: "test".into(),
                revision: 3,
            }),
            HostCommand::Settings(SettingsRequest::SelectProfile {
                profile: "invalid".into(),
            }),
        ]
        .into_iter()
        .enumerate()
        {
            ui.try_send(command).unwrap();
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    let received = seen.lock().unwrap().iter().filter(|r| r["op"] == "tui.task" || r["op"] == "tui.settings_change").count();
                    if received > index && matches!(ui.latest(), HostEvent::ControlResult(Err(ref error)) if error == "host rejected") { break; }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }).await.unwrap();
        }
        ui.try_send(HostCommand::Refresh).unwrap();
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                if matches!(ui.latest(), HostEvent::Snapshot { .. }) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        assert!(
            matches!(ui.latest(), HostEvent::Snapshot { plugins, settings, .. }
            if plugins[0]["name"] == "Remote plugin" && settings["current_profile"] == "remote-profile")
        );
        let mut app = noko_tui::app::App::new(ui);
        app.handle_event(crossterm::event::Event::Key(
            crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Char('8'),
                crossterm::event::KeyModifiers::NONE,
            ),
        ));
        let mut terminal =
            ratatui::Terminal::new(ratatui::backend::TestBackend::new(120, 24)).unwrap();
        app.draw(&mut terminal).unwrap();
        let screen: String = terminal
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|cell| cell.symbol())
            .collect();
        assert!(screen.contains("Current profile: remote-profile"));
        let requests = seen.lock().unwrap().clone();
        assert!(
            requests
                .iter()
                .any(|r| r["op"] == "tui.task" && r["args"]["Cancel"]["revision"] == 3)
        );
        assert!(requests.iter().any(|r| r["op"] == "tui.settings_change"
            && r["args"]["SelectProfile"]["profile"] == "invalid"));
        cancel.cancel();
        worker.await.unwrap();
        shutdown.cancel();
        server.await.unwrap();
    }

    #[tokio::test]
    async fn remote_bridge_preserves_proxy_prefix_with_or_without_trailing_slash() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let shutdown = CancellationToken::new();
        let stop = shutdown.clone();
        let app = Router::new()
            .route("/proxy/noko/api/v1/tui/control", post(handler))
            .with_state(seen.clone());
        let server = tokio::spawn(async move {
            axum::serve(listener, app)
                .with_graceful_shutdown(stop.cancelled_owned())
                .await
                .unwrap()
        });
        let dir = tempfile::tempdir().unwrap();
        let token = dir.path().join("token");
        std::fs::write(&token, "synthetic-token").unwrap();
        for suffix in ["/proxy/noko", "/proxy/noko/"] {
            let cancel = CancellationToken::new();
            let (mut ui, worker) = connect(
                Url::parse(&format!("http://{address}{suffix}")).unwrap(),
                token.clone(),
                cancel.clone(),
            )
            .await
            .unwrap();
            assert!(matches!(ui.latest(), HostEvent::Snapshot { .. }));
            cancel.cancel();
            worker.await.unwrap();
        }
        {
            let requests = seen.lock().unwrap();
            let operations: Vec<_> = requests
                .iter()
                .map(|request| request["op"].as_str().unwrap())
                .collect();
            assert_eq!(
                operations,
                [
                    "tui.drones",
                    "tui.tasks",
                    "tui.workflows",
                    "tui.monitor",
                    "tui.plugins",
                    "tui.settings",
                    "tui.drones",
                    "tui.tasks",
                    "tui.workflows",
                    "tui.monitor",
                    "tui.plugins",
                    "tui.settings"
                ]
            );
        }
        shutdown.cancel();
        server.await.unwrap();
    }
}
