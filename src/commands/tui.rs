//! Terminal front-end command and connection selection.
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::Composition,
};
use std::{future::Future, path::PathBuf, pin::Pin};
use tokio_util::sync::CancellationToken;

#[cfg(test)]
mod busy_turn_test;
mod remote;

#[derive(Debug, PartialEq, Eq)]
enum Mode {
    Embedded,
    Socket(PathBuf),
    Connect(url::Url, PathBuf),
}

struct Command {
    mode: Mode,
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko tui [--socket PATH | --connect URL --auth-token-file PATH]\n\nStart an embedded serve host or attach to a running serve host."
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    Ok(Box::new(Command {
        mode: parse_mode(argv)?,
    }))
}

fn parse_mode(argv: &[String]) -> Result<Mode, UsageError> {
    let mut selected = false;
    let mut mode = Mode::Embedded;
    let mut token_file = None;
    let mut args = argv.iter();
    while let Some(arg) = args.next() {
        let (flag, attached) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(f, v)| (f, Some(v)));
        if !matches!(flag, "--socket" | "--connect" | "--auth-token-file") {
            return Err(UsageError(format!("unknown option: {flag}")));
        }
        if flag != "--auth-token-file" && selected {
            return Err(UsageError(
                "choose only one of --socket and --connect".into(),
            ));
        }
        if flag != "--auth-token-file" {
            selected = true;
        }
        let value = attached
            .or_else(|| args.next().map(String::as_str))
            .filter(|value| !value.is_empty() && !value.starts_with("--"))
            .ok_or_else(|| UsageError(format!("missing value for {flag}")))?;
        if flag == "--auth-token-file" {
            if token_file.replace(PathBuf::from(value)).is_some() {
                return Err(UsageError("duplicate --auth-token-file".into()));
            }
        } else if flag == "--connect" {
            let url = url::Url::parse(value).map_err(|_| UsageError("invalid serve URL".into()))?;
            // URL parsing normalizes an empty userinfo component away, so check
            // the original authority before allowing a credential-bearing URL.
            let authority = value
                .split_once("://")
                .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or_default())
                .unwrap_or_default();
            let loopback = match url.host() {
                Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                _ => false,
            };
            if authority.contains('@')
                || !url.username().is_empty()
                || url.password().is_some()
                || url.query().is_some()
                || url.fragment().is_some()
                || !(url.scheme() == "https" || (url.scheme() == "http" && loopback))
                || url.host().is_none()
            {
                return Err(UsageError("serve URL must be HTTPS or loopback-IP HTTP without userinfo, query, or fragment".into()));
            }
            mode = Mode::Connect(url, PathBuf::new());
        } else {
            mode = Mode::Socket(PathBuf::from(value));
        }
    }
    match (mode, token_file) {
        (Mode::Connect(url, _), Some(token)) => Ok(Mode::Connect(url, token)),
        (Mode::Connect(..), None) => Err(UsageError("--connect requires --auth-token-file".into())),
        (_, Some(_)) => Err(UsageError("--auth-token-file requires --connect".into())),
        (mode, None) => Ok(mode),
    }
}

impl Invocation for Command {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let host_cancel = cancel.child_token();
            let connection = match self.mode {
                Mode::Embedded => connect_embedded(ctx, host_cancel.clone()).await,
                Mode::Socket(socket) => connect_profile_socket(socket, host_cancel.clone()).await,
                Mode::Connect(url, token_file) => {
                    remote::connect(url, token_file, host_cancel.clone()).await
                }
            };
            let (ui, worker) = match connection {
                Ok(connection) => connection,
                Err(error) => {
                    eprintln!("TUI host connection failed: {error}");
                    return ExitStatus::Failure;
                }
            };
            let ui_cancel = cancel.clone();
            let result =
                tokio::task::spawn_blocking(move || noko_tui::app::run_terminal(ui, ui_cancel))
                    .await;
            host_cancel.cancel();
            let _ = worker.await;
            match result {
                Ok(Ok(())) => ExitStatus::Success,
                Ok(Err(error)) => {
                    eprintln!("TUI failed: {error}");
                    ExitStatus::Failure
                }
                Err(error) => {
                    eprintln!("TUI worker failed: {error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

async fn connect_embedded(
    ctx: &Composition,
    cancel: CancellationToken,
) -> Result<(noko_tui::bridge::UiBridge, tokio::task::JoinHandle<()>), String> {
    let ctx = Composition {
        parity_overrides: ctx.parity_overrides.clone(),
        env: ctx.env.clone(),
        home: ctx.home.clone(),
        cwd: ctx.cwd.clone(),
        app_root: ctx.app_root.clone(),
        executable: ctx.executable.clone(),
    };
    let root = ctx.app_root.clone();
    let socket = root.join("control.sock");
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let host_cancel = cancel.child_token();
    let serve_cancel = host_cancel.clone();
    let mut serve = tokio::spawn(async move {
        let options = crate::composition::serve::ServeOptions {
            port: 0,
            ready: Some(ready_tx),
            ..Default::default()
        };
        crate::composition::serve::run(&ctx, options, serve_cancel).await
    });
    tokio::select! {
        result = &mut serve => return Err(match result {
            Ok(Err(error)) => error,
            Ok(Ok(())) => "embedded serve exited before becoming ready".into(),
            Err(error) => error.to_string(),
        }),
        result = ready_rx => if result.is_err() {
            let result = serve.await;
            return Err(format!("embedded serve did not become ready: {result:?}"));
        },
        () = cancel.cancelled() => {
            host_cancel.cancel();
            let _ = serve.await;
            return Err("embedded serve cancelled".into());
        }
    }
    let connection = connect_socket(root, socket, host_cancel.clone()).await;
    let (ui, bridge_worker) = match connection {
        Ok(connection) => connection,
        Err(error) => {
            host_cancel.cancel();
            let _ = serve.await;
            return Err(error);
        }
    };
    let worker = tokio::spawn(async move {
        tokio::select! {
            () = cancel.cancelled() => {},
            _ = &mut serve => {},
        }
        host_cancel.cancel();
        let _ = bridge_worker.await;
        if !serve.is_finished() {
            let _ = serve.await;
        }
    });
    Ok((ui, worker))
}

async fn socket_combined_snapshot(
    root: PathBuf,
    socket: PathBuf,
    cancel: CancellationToken,
) -> Result<noko_tui::bridge::HostEvent, String> {
    let mut responses = Vec::new();
    for op in [
        "tui.drones",
        "tui.tasks",
        "tui.workflows",
        "tui.monitor",
        "tui.plugins",
        "tui.settings",
    ] {
        let result = crate::composition::instances::client::request_at(
            &root,
            &socket,
            op,
            &serde_json::Value::Null,
            &cancel,
        )
        .await;
        responses.push(result);
    }
    let responses: [_; 6] = responses
        .try_into()
        .map_err(|_| "invalid snapshot operation count")?;
    Ok(noko_tui::bridge::snapshot_from_results(responses))
}

async fn socket_cancel(
    root: PathBuf,
    socket: PathBuf,
    drone_id: String,
    cancel: CancellationToken,
) -> Result<(), String> {
    socket_control(
        root,
        socket,
        "tui.cancel_drone",
        serde_json::json!({"drone_id": drone_id}),
        cancel,
    )
    .await
}

async fn socket_control(
    root: PathBuf,
    socket: PathBuf,
    op: &'static str,
    args: serde_json::Value,
    cancel: CancellationToken,
) -> Result<(), String> {
    crate::composition::instances::client::request_at(&root, &socket, op, &args, &cancel).await?;
    Ok(())
}

async fn connect_profile_socket(
    socket: PathBuf,
    cancel: CancellationToken,
) -> Result<(noko_tui::bridge::UiBridge, tokio::task::JoinHandle<()>), String> {
    let root = socket
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(std::path::Path::new("."))
        .to_path_buf();
    connect_socket(root, socket, cancel).await
}

async fn connect_socket(
    root: PathBuf,
    socket: PathBuf,
    cancel: CancellationToken,
) -> Result<(noko_tui::bridge::UiBridge, tokio::task::JoinHandle<()>), String> {
    use noko_tui::bridge::{HostCommand, HostEvent, channel};
    let initial = socket_combined_snapshot(root.clone(), socket.clone(), cancel.clone()).await?;
    let (ui, mut host) = channel();
    host.events.send_replace(initial);
    let worker = tokio::spawn(async move {
        let mut refresh = tokio::time::interval_at(
            tokio::time::Instant::now() + std::time::Duration::from_secs(2),
            std::time::Duration::from_secs(2),
        );
        loop {
            tokio::select! {
                () = cancel.cancelled() => break,
                command = host.commands.recv() => {
                    match command {
                        None => break,
                        Some(HostCommand::Refresh) => {},
                        Some(HostCommand::CancelDrone { drone_id }) => {
                            let result = socket_cancel(root.clone(), socket.clone(), drone_id, cancel.clone())
                                .await
                                .map(|()| "cancellation requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Answer { drone_id, request_id, option }) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.answer", serde_json::json!({"drone_id": drone_id, "request_id": request_id, "option": option})
                            , cancel.clone()).await.map(|()| "answer requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Approve { proposal_id, decision }) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.approve", serde_json::json!({"proposal_id": proposal_id, "decision": decision})
                            , cancel.clone()).await.map(|()| "proposal decision requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::ManualControl(request)) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.manual_control", serde_json::to_value(request).expect("manual request serializes")
                            , cancel.clone()).await.map(|()| "manual control requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Task(request)) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.task", serde_json::to_value(request).expect("task request serializes")
                            , cancel.clone()).await.map(|()| "task control requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Settings(request)) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.settings_change", serde_json::to_value(request).expect("settings request serializes")
                            , cancel.clone()).await.map(|()| "settings change requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Plugin(request)) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.plugin", serde_json::to_value(request).expect("plugin request serializes")
                            , cancel.clone()).await.map(|()| "plugin request accepted".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::SetSandboxCeiling(policy)) => {
                            let result = socket_control(
                                root.clone(),
                                socket.clone(),
                                "tui.set_sandbox_ceiling", serde_json::to_value(policy).expect("sandbox policy serializes")
                            , cancel.clone()).await.map(|()| "sandbox request accepted".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                        Some(HostCommand::Handoff { thread_ref, target }) => {
                            let result = socket_control(
                                root.clone(), socket.clone(), "tui.handoff",
                                serde_json::json!({"thread_ref": thread_ref, "target": target}),
                            cancel.clone()).await.map(|()| "handoff requested".to_owned());
                            host.events.send_replace(HostEvent::ControlResult(result));
                            continue;
                        }
                    }
                }
                _ = refresh.tick() => {}
            }
            let event = match socket_combined_snapshot(root.clone(), socket.clone(), cancel.clone())
                .await
            {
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

    /// Short per-test directory so Unix socket paths stay under SUN_LEN even
    /// when TMPDIR is long.
    fn short_socket_dir() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("nk-tui-")
            .tempdir_in("/tmp")
            .unwrap()
    }

    #[tokio::test]
    async fn embedded_host_starts_and_delivers_drone_snapshot() {
        let home = test_short_socket::home();
        let home = home.path().canonicalize().unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: home.clone(),
            cwd: home.clone(),
            app_root: home.join(".noko/nokoapp"),
            executable: std::env::current_exe().unwrap(),
        };
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect_embedded(&ctx, cancel.clone()).await.unwrap();
        assert!(
            matches!(ui.latest(), noko_tui::bridge::HostEvent::Snapshot { drones: value, .. } if value == serde_json::json!([]))
        );
        let dir = noko_app_core::paths::HostPaths {
            app_root: ctx.app_root.clone(),
        }
        .sessions_store_dir();
        let store = noko_store_sqlite::SqliteStore::from_database(
            noko_store_sqlite::schema::open(&dir).unwrap(),
        );
        store.transaction(|tx| {
            tx.connection().execute("INSERT INTO workflow_monitor_authority VALUES ('embedded-test', 4, 1, 2, 1)", [])
                .map_err(|e| noko_session::store::StoreError::Backend(e.to_string()))?;
            Ok(())
        }).unwrap();
        ui.try_send(noko_tui::bridge::HostCommand::Refresh).unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if matches!(ui.latest(), noko_tui::bridge::HostEvent::Snapshot { monitors, .. } if monitors[0]["session_id"] == "embedded-test" && monitors[0]["intervention_count"] == 2) { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        let mut app = noko_tui::app::App::new(ui);
        app.handle_event(crossterm::event::Event::Key(
            crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Char('2'),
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
        assert!(screen.contains("embedded-test"));
        cancel.cancel();
        tokio::time::timeout(std::time::Duration::from_secs(10), worker)
            .await
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn profile_socket_reads_token_beside_socket() {
        use std::{
            io::{BufRead, BufReader, Write},
            os::unix::{fs::PermissionsExt, net::UnixListener},
        };
        let root = short_socket_dir();
        let root_path = root.path().canonicalize().unwrap();
        let profile = root_path.join("profile");
        std::fs::create_dir(&profile).unwrap();
        std::fs::set_permissions(&profile, std::fs::Permissions::from_mode(0o700)).unwrap();
        for (directory, byte) in [(root_path.as_path(), 'a'), (profile.as_path(), 'b')] {
            let path = directory.join("operator.token");
            std::fs::write(&path, byte.to_string().repeat(64)).unwrap();
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let socket = profile.join("control.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = std::thread::spawn(move || {
            for _ in 0..6 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                assert_eq!(request["token"], "b".repeat(64));
                writeln!(stream, "{}", serde_json::json!({"ok":true,"result":[]})).unwrap();
            }
        });
        let cancel = CancellationToken::new();
        let (_ui, worker) = connect_profile_socket(socket, cancel.clone())
            .await
            .unwrap();
        cancel.cancel();
        worker.await.unwrap();
        server.join().unwrap();
    }

    #[tokio::test]
    async fn socket_delivers_initial_and_refreshed_drone_snapshots() {
        use noko_tui::bridge::{HostCommand, HostEvent};
        use std::{
            io::{BufRead, BufReader, Write},
            os::unix::{fs::PermissionsExt, net::UnixListener},
        };

        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let token_path = root_path.join("operator.token");
        std::fs::write(&token_path, "a".repeat(64)).unwrap();
        std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let socket_dir = short_socket_dir();
        let socket = socket_dir.path().join("control.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let settings_root = root_path.clone();
        std::fs::create_dir_all(settings_root.join("profiles/socket-profile")).unwrap();
        crate::composition::instances::profile::activate(&settings_root, "socket-profile").unwrap();
        let server = std::thread::spawn(move || {
            for id in ["first", "second"] {
                for op in [
                    "tui.drones",
                    "tui.tasks",
                    "tui.workflows",
                    "tui.monitor",
                    "tui.plugins",
                    "tui.settings",
                ] {
                    let (mut stream, _) = listener.accept().unwrap();
                    let mut line = String::new();
                    BufReader::new(&stream).read_line(&mut line).unwrap();
                    let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                    assert_eq!(request["op"], op);
                    assert_eq!(request["token"], "a".repeat(64));
                    let result = match op {
                        "tui.drones" => serde_json::json!([{"id":id}]),
                        "tui.plugins" => {
                            serde_json::json!([{"id":"socket-plugin", "name":"Socket plugin", "enabled":true}])
                        }
                        "tui.settings" => {
                            crate::composition::instances::tui_snapshot::settings(&settings_root)
                                .unwrap()
                        }
                        _ => serde_json::json!([]),
                    };
                    writeln!(stream, "{}", serde_json::json!({"ok":true,"result":result})).unwrap();
                }
            }
        });
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect_socket(root_path, socket, cancel.clone())
            .await
            .unwrap();
        assert!(
            matches!(ui.latest(), HostEvent::Snapshot { drones, plugins, settings, .. }
                if drones[0]["id"] == "first" && plugins[0]["name"] == "Socket plugin"
                && settings["current_profile"] == "socket-profile")
        );
        ui.try_send(HostCommand::Refresh).unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if matches!(ui.latest(), HostEvent::Snapshot { drones: value, .. } if value[0]["id"] == "second") { break; }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        }).await.unwrap();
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
        assert!(screen.contains("Current profile: socket-profile"));
        cancel.cancel();
        worker.await.unwrap();
        server.join().unwrap();
    }

    #[tokio::test]
    async fn socket_forwards_cancel_and_reports_host_rejection() {
        use noko_tui::bridge::{HostCommand, HostEvent};
        use std::{
            io::{BufRead, BufReader, Write},
            os::unix::{fs::PermissionsExt, net::UnixListener},
        };
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let token_path = root_path.join("operator.token");
        std::fs::write(&token_path, "a".repeat(64)).unwrap();
        std::fs::set_permissions(&token_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let socket_dir = short_socket_dir();
        let socket = socket_dir.path().join("control.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = std::thread::spawn(move || {
            for index in 0..7 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                if index < 6 {
                    assert_eq!(
                        request["op"],
                        if index == 0 {
                            "tui.drones"
                        } else if index == 1 {
                            "tui.tasks"
                        } else if index == 2 {
                            "tui.workflows"
                        } else if index == 3 {
                            "tui.monitor"
                        } else if index == 4 {
                            "tui.plugins"
                        } else {
                            "tui.settings"
                        }
                    );
                    writeln!(stream, "{{\"ok\":true,\"result\":[]}}").unwrap();
                } else {
                    assert_eq!(request["op"], "tui.cancel_drone");
                    assert_eq!(
                        request["args"]["drone_id"],
                        "018f0000-0000-7000-8000-000000000001"
                    );
                    writeln!(stream, "{{\"ok\":false,\"error\":\"drone not found\"}}").unwrap();
                }
            }
        });
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect_socket(root_path, socket, cancel.clone())
            .await
            .unwrap();
        ui.try_send(HostCommand::CancelDrone {
            drone_id: "018f0000-0000-7000-8000-000000000001".into(),
        })
        .unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if matches!(ui.latest(), HostEvent::ControlResult(Err(error)) if error == "drone not found") {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        }).await.unwrap();
        cancel.cancel();
        worker.await.unwrap();
        server.join().unwrap();
    }

    #[tokio::test]
    async fn socket_round_trips_task_and_settings_rejections() {
        use noko_app_core::tui_bridge::{SettingsRequest, TaskRequest};
        use noko_tui::bridge::{HostCommand, HostEvent};
        use std::{
            io::{BufRead, BufReader, Write},
            os::unix::{fs::PermissionsExt, net::UnixListener},
        };
        let root = tempfile::tempdir().unwrap();
        let root_path = root.path().canonicalize().unwrap();
        let token = root_path.join("operator.token");
        std::fs::write(&token, "a".repeat(64)).unwrap();
        std::fs::set_permissions(&token, std::fs::Permissions::from_mode(0o600)).unwrap();
        let socket_dir = short_socket_dir();
        let socket = socket_dir.path().join("control.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = std::thread::spawn(move || {
            let mut rejected = 0;
            while rejected < 2 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                match request["op"].as_str().unwrap() {
                    "tui.task" | "tui.settings_change" => {
                        let error = format!("rejected {}", rejected + 6);
                        writeln!(
                            stream,
                            "{}",
                            serde_json::json!({"ok": false, "error": error})
                        )
                        .unwrap();
                        rejected += 1;
                    }
                    _ => writeln!(stream, "{{\"ok\":true,\"result\":[]}}").unwrap(),
                }
            }
        });
        let cancel = CancellationToken::new();
        let (mut ui, worker) = connect_socket(root_path, socket, cancel.clone())
            .await
            .unwrap();
        let requests = [
            HostCommand::Task(TaskRequest::Cancel {
                task_id: "test".into(),
                revision: 3,
            }),
            HostCommand::Settings(SettingsRequest::SelectProfile {
                profile: "invalid".into(),
            }),
        ];
        for (index, request) in requests.into_iter().enumerate() {
            ui.try_send(request).unwrap();
            let expected = format!("rejected {}", index + 6);
            tokio::time::timeout(std::time::Duration::from_secs(5), async {
                loop {
                    if matches!(ui.latest(), HostEvent::ControlResult(Err(ref error)) if error == &expected) { break; }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
            }).await.unwrap();
        }
        cancel.cancel();
        worker.await.unwrap();
        server.join().unwrap();
    }

    #[test]
    fn validates_connection_modes() {
        assert!(parse(TopLevel::Tui, &[]).is_ok());
        assert!(parse(TopLevel::Tui, &["--socket".into(), "/tmp/noko.sock".into()]).is_ok());
        assert!(
            parse(
                TopLevel::Tui,
                &[
                    "--connect=http://127.0.0.1:8787".into(),
                    "--auth-token-file=x".into()
                ]
            )
            .is_ok()
        );
        assert!(
            parse(
                TopLevel::Tui,
                &[
                    "--connect=https://example.test".into(),
                    "--auth-token-file=x".into()
                ]
            )
            .is_ok()
        );
        assert!(parse(TopLevel::Tui, &["--connect=http://example.test".into()]).is_err());
        assert!(parse(TopLevel::Tui, &["--connect=http://localhost".into()]).is_err());
        assert!(parse(TopLevel::Tui, &["--connect=https://@example.test".into()]).is_err());
        assert!(
            parse(
                TopLevel::Tui,
                &[
                    "--connect=http://[::1]:8787".into(),
                    "--auth-token-file=x".into()
                ]
            )
            .is_ok()
        );
        assert!(
            parse(
                TopLevel::Tui,
                &["--connect=https://user@example.test".into()]
            )
            .is_err()
        );
        assert!(
            parse(
                TopLevel::Tui,
                &[
                    "--socket".into(),
                    "a".into(),
                    "--connect".into(),
                    "https://example.test".into()
                ]
            )
            .is_err()
        );
        assert!(parse(TopLevel::Tui, &["--connect".into()]).is_err());
        assert_eq!(parse_mode(&[]).unwrap(), Mode::Embedded);
        assert_eq!(
            parse_mode(&["--socket=/tmp/noko.sock".into()]).unwrap(),
            Mode::Socket(PathBuf::from("/tmp/noko.sock"))
        );
        assert!(matches!(
            parse_mode(&[
                "--connect=https://example.test".into(),
                "--auth-token-file=x".into()
            ])
            .unwrap(),
            Mode::Connect(..)
        ));
    }
}

#[cfg(test)]
mod test_short_socket {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/support/short_socket.rs"
    ));
}
