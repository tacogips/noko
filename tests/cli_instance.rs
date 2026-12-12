#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;

use config_db::IsolatedNokoEnv;
use std::{
    collections::BTreeSet,
    io::Read,
    path::Path,
    process::{Child, Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};
struct TestHome(IsolatedNokoEnv);
impl TestHome {
    fn path(&self) -> &Path {
        self.0.home_dir()
    }
}

fn test_home() -> TestHome {
    TestHome(IsolatedNokoEnv::new())
}

fn xdg(home: &Path) -> std::path::PathBuf {
    home.parent().unwrap().join("xdg")
}

fn command(home: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
    for (key, _) in std::env::vars_os() {
        if key
            .to_str()
            .is_some_and(|name| name.starts_with("NOKO_") || name == "RIELA_GIT_EXECUTABLE")
        {
            command.env_remove(key);
        }
    }
    command
        .env("HOME", home)
        .env("XDG_CONFIG_HOME", xdg(home))
        .current_dir(home);
    command
}

fn run(home: &Path, args: &[&str]) -> Output {
    let home = home.canonicalize().unwrap();
    command(&home).args(args).output().unwrap()
}
fn success(home: &Path, args: &[&str]) -> String {
    let output = run(home, args);
    assert!(
        output.status.success(),
        "{:?}: {}",
        args,
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}
fn fixture(home: &Path) {
    let flow = home.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    success(home, &["workflow", "register", flow.to_str().unwrap()]);
}
fn create(home: &Path, name: &str) {
    success(home, &["instance", "create", name, "--workflow", "fixture"]);
}
#[cfg(unix)]
fn slow_fixture(home: &Path) {
    use std::os::unix::fs::PermissionsExt;

    let program = home.join("slow-codex");
    std::fs::write(
        &program,
        r##"#!/bin/sh
IFS= read -r init || exit 10
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 11
IFS= read -r thread || exit 12
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 13
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
touch "$HOME/agent-started"
while IFS= read -r ignored; do :; done
"##,
    )
    .unwrap();
    std::fs::set_permissions(program, std::fs::Permissions::from_mode(0o755)).unwrap();
    let flow = home.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodeRegistry":[{"id":"run","nodeFile":"node.json"}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    std::fs::write(
        flow.join("node.json"),
        r#"{"nodeType":"agent","executionBackend":"codex-agent","promptTemplate":"test"}"#,
    )
    .unwrap();
    success(home, &["workflow", "register", flow.to_str().unwrap()]);
}
struct Server(Child);
impl Server {
    fn start(home: &Path) -> Self {
        Self::start_profile(home, "default")
    }
    fn start_profile(home: &Path, profile: &str) -> Self {
        let home = home.canonicalize().unwrap();
        let mut child = command(&home)
            .args(["serve", "--port", "0"])
            .args(["--profile", profile])
            .env("NOKO_CODEX_AGENT_EXECUTABLE", home.join("slow-codex"))
            .stdout(Stdio::null())
            .stderr(Stdio::from(
                std::fs::File::create(home.join("test-server.stderr")).unwrap(),
            ))
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(90);
        let root = home.join(".noko/nokoapp");
        let socket = if profile == "default" {
            root.join("control.sock")
        } else {
            root.join("profiles").join(profile).join("control.sock")
        };
        while !socket.exists() {
            if let Some(status) = child.try_wait().unwrap() {
                let error =
                    std::fs::read_to_string(home.join("test-server.stderr")).unwrap_or_default();
                panic!("server exited {status} before control socket appeared: {error}");
            }
            assert!(Instant::now() < deadline, "server did not start");
            thread::sleep(Duration::from_millis(25));
        }
        Self(child)
    }
}
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn instance_paths_match_catalog() {
    let home = test_home();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(p, _)| p.starts_with("noko instance "))
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(p, _)| *p).collect();
    assert_eq!(
        paths,
        [
            "noko instance list",
            "noko instance show",
            "noko instance create",
            "noko instance update",
            "noko instance remove",
            "noko instance reload",
            "noko instance run",
            "noko instance executions",
            "noko instance cancel"
        ]
        .into_iter()
        .collect()
    );
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let help = success(home.path(), &args);
        for option in options {
            assert!(help.contains(option), "{path}: missing {option}");
        }
    }
}
#[test]
fn instance_create_show_update_remove_roundtrip() {
    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    assert!(success(home.path(), &["instance", "show", "alpha"]).contains("alpha"));
    success(
        home.path(),
        &["instance", "update", "alpha", "--display-name", "Updated"],
    );
    assert!(success(home.path(), &["instance", "show", "alpha"]).contains("Updated"));
    success(home.path(), &["instance", "remove", "alpha"]);
    assert!(
        !run(home.path(), &["instance", "show", "alpha"])
            .status
            .success()
    );
}
#[test]
fn instance_list_scope_all() {
    let home = test_home();
    fixture(home.path());
    create(home.path(), "project-one");
    success(
        home.path(),
        &[
            "instance",
            "create",
            "user-one",
            "--workflow",
            "fixture",
            "--instance-scope",
            "user",
        ],
    );
    let list = success(home.path(), &["instance", "list", "--scope", "all"]);
    assert!(
        list.contains("project-one") && list.contains("user-one"),
        "{list}"
    );
    let list = success(
        home.path(),
        &["instance", "list", "--scope", "all", "--output", "json"],
    );
    let envelope: serde_json::Value = serde_json::from_str(&list).unwrap();
    let rows = envelope["instances"].as_array().unwrap();
    assert!(
        rows.iter()
            .any(|row| row.to_string().contains("project-one"))
    );
    assert!(rows.iter().any(|row| row.to_string().contains("user-one")));
}
#[test]
fn instance_env_values_never_printed() {
    let home = test_home();
    fixture(home.path());
    std::fs::write(
        home.path().join("envfile"),
        "FILE_SECRET=synthetic-file-value\n",
    )
    .unwrap();
    for args in [
        vec![
            "instance",
            "create",
            "alpha",
            "--workflow",
            "fixture",
            "--env",
            "TOKEN=synthetic-secret-value",
            "--env-file",
            "envfile",
        ],
        vec!["instance", "show", "alpha"],
        vec!["instance", "list"],
    ] {
        let output = success(home.path(), &args);
        assert!(
            !output.contains("synthetic-secret-value") && !output.contains("synthetic-file-value"),
            "{output}"
        );
    }
}
#[test]
fn instance_rejects_invalid_environment_names_and_json_objects() {
    let home = test_home();
    fixture(home.path());
    for entry in ["=value", "BAD-NAME=value", "MISSING_EQUALS"] {
        let output = run(
            home.path(),
            &[
                "instance",
                "create",
                "alpha",
                "--workflow",
                "fixture",
                "--env",
                entry,
            ],
        );
        assert!(!output.status.success(), "accepted {entry}: {output:?}");
    }
    for option in ["--variables", "--node-patch"] {
        for value in ["[1]", "null", "{broken"] {
            let output = run(
                home.path(),
                &[
                    "instance",
                    "create",
                    "alpha",
                    "--workflow",
                    "fixture",
                    option,
                    value,
                ],
            );
            assert_eq!(
                output.status.code(),
                Some(2),
                "{option}={value}: {output:?}"
            );
        }
    }
}
#[test]
#[cfg(unix)]
fn instance_definition_is_owner_private() {
    use std::os::unix::fs::PermissionsExt;
    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    let mode = std::fs::metadata(home.path().join(".noko/instances/alpha.json"))
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(mode, 0o600);
}
#[test]
fn instance_reload_without_app_returns_app_not_running() {
    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    let output = run(home.path(), &["instance", "reload", "alpha"]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        )
        .contains("app_not_running")
    );
}
#[test]
fn instance_run_wait_via_control_socket() {
    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    let _server = Server::start(home.path());
    let output = success(home.path(), &["instance", "run", "alpha", "--wait"]);
    let output: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(output["status"], "completed", "{output}");
    assert!(output["sessionId"].as_str().is_some(), "{output}");
}

#[test]
#[cfg(target_os = "macos")]
fn instance_run_executes_installed_plugin_action() {
    use std::os::unix::fs::PermissionsExt;

    let home = test_home();
    let source = home.path().join("plugin-source");
    std::fs::create_dir_all(source.join("bin")).unwrap();
    std::fs::write(
        source.join("noko-plugin.toml"),
        include_str!("fixtures/plugin-action/noko-plugin.toml"),
    )
    .unwrap();
    let program = source.join("bin/fixture-action");
    std::fs::write(
        &program,
        "#!/bin/sh\ntest -n \"$NOKO_PLUGIN_AUTH_TOKEN\" || exit 12\ntest -n \"$NOKO_SOCKET_PATH\" || exit 13\nprintf '%s\\n' '{\"value\":42}'\n",
    )
    .unwrap();
    std::fs::set_permissions(program, std::fs::Permissions::from_mode(0o755)).unwrap();
    success(
        home.path(),
        &[
            "node",
            "install",
            "fixture-action",
            "--scope",
            "project",
            "--source",
            source.to_str().unwrap(),
        ],
    );
    let flow = home.path().join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"fixture-action/run","config":{}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    success(
        home.path(),
        &["workflow", "register", flow.to_str().unwrap()],
    );
    create(home.path(), "alpha");
    let _server = Server::start(home.path());
    let output = success(home.path(), &["instance", "run", "alpha", "--wait"]);
    let output: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(output["status"], "completed", "{output}");
    use noko_session::{SessionId, SessionStore};
    let session = SessionId::new(output["sessionId"].as_str().unwrap()).unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open_db_file(home.0.database_path()).unwrap(),
    );
    let snapshot = store.load(&session).unwrap();
    assert_eq!(
        snapshot.executions[0].accepted_output.as_ref().unwrap(),
        &serde_json::json!({"value":42})
    );
}
#[test]
#[cfg(unix)]
fn instance_wait_ends_when_server_shuts_down() {
    let home = test_home();
    slow_fixture(home.path());
    create(home.path(), "alpha");
    let mut server = Server::start(home.path());
    let mut client = Server(
        command(home.path())
            .args(["instance", "run", "alpha", "--wait"])
            .stdout(Stdio::from(
                std::fs::File::create(home.path().join("test-client.stdout")).unwrap(),
            ))
            .stderr(Stdio::from(
                std::fs::File::create(home.path().join("test-client.stderr")).unwrap(),
            ))
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(30);
    while !home.path().join("agent-started").exists() {
        assert!(
            client.0.try_wait().unwrap().is_none(),
            "client exited before workflow started; executions: {}; stdout: {}; client: {}; server: {}",
            String::from_utf8_lossy(&run(home.path(), &["instance", "executions", "alpha"]).stdout),
            std::fs::read_to_string(home.path().join("test-client.stdout")).unwrap_or_default(),
            std::fs::read_to_string(home.path().join("test-client.stderr")).unwrap_or_default(),
            std::fs::read_to_string(home.path().join("test-server.stderr")).unwrap_or_default()
        );
        assert!(Instant::now() < deadline, "workflow did not start");
        thread::sleep(Duration::from_millis(25));
    }
    assert!(
        Command::new("kill")
            .args(["-INT", &server.0.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut server_status = None;
    let mut client_status = None;
    while server_status.is_none() || client_status.is_none() {
        if server_status.is_none() {
            server_status = server.0.try_wait().unwrap();
        }
        if client_status.is_none() {
            client_status = client.0.try_wait().unwrap();
        }
        assert!(
            Instant::now() < deadline,
            "server or waiting client did not exit"
        );
        thread::sleep(Duration::from_millis(25));
    }
    assert!(!client_status.unwrap().success());
}
#[test]
#[cfg(unix)]
fn disconnected_wait_does_not_block_server_shutdown() {
    let home = test_home();
    slow_fixture(home.path());
    create(home.path(), "alpha");
    let mut server = Server::start(home.path());
    let mut client = Server(
        command(home.path())
            .args(["instance", "run", "alpha", "--wait"])
            .stdout(Stdio::from(
                std::fs::File::create(home.path().join("test-client.stdout")).unwrap(),
            ))
            .stderr(Stdio::from(
                std::fs::File::create(home.path().join("test-client.stderr")).unwrap(),
            ))
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(30);
    while !home.path().join("agent-started").exists() {
        assert!(
            client.0.try_wait().unwrap().is_none(),
            "executions: {}; stdout: {}; client: {}; server: {}",
            String::from_utf8_lossy(&run(home.path(), &["instance", "executions", "alpha"]).stdout),
            std::fs::read_to_string(home.path().join("test-client.stdout")).unwrap_or_default(),
            std::fs::read_to_string(home.path().join("test-client.stderr")).unwrap_or_default(),
            std::fs::read_to_string(home.path().join("test-server.stderr")).unwrap_or_default()
        );
        assert!(Instant::now() < deadline, "workflow did not start");
        thread::sleep(Duration::from_millis(25));
    }
    client.0.kill().unwrap();
    client.0.wait().unwrap();
    // Each reload waits for the same still-running execution. Exceed the
    // server's 32-connection limit to show disconnected requests release slots.
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    let app = home.path().join(".noko/nokoapp");
    let token = std::fs::read_to_string(app.join("operator.token")).unwrap();
    for _ in 0..40 {
        let mut socket = UnixStream::connect(app.join("control.sock")).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_millis(50)))
            .unwrap();
        writeln!(
            socket,
            "{}",
            serde_json::json!({
                "token": token,
                "op": "instance.reload",
                "args": {"identity": "alpha", "cwd": home.path(), "waitIdle": true}
            })
        )
        .unwrap();
        let mut byte = [0];
        let error = socket
            .read(&mut byte)
            .expect_err("idle wait unexpectedly returned");
        assert!(matches!(
            error.kind(),
            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
        ));
    }
    let mut socket = UnixStream::connect(app.join("control.sock")).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    writeln!(
        socket,
        "{}",
        serde_json::json!({
            "token": token,
            "op": "instance.executions",
            "args": {"identity": "alpha", "cwd": home.path()}
        })
    )
    .unwrap();
    let mut response = String::new();
    BufReader::new(socket).read_line(&mut response).unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&response).unwrap()["ok"],
        true
    );
    assert!(
        Command::new("kill")
            .args(["-INT", &server.0.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    while server.0.try_wait().unwrap().is_none() {
        assert!(
            Instant::now() < deadline,
            "server did not stop after client disconnected"
        );
        thread::sleep(Duration::from_millis(25));
    }
}
#[test]
#[cfg(unix)]
fn instance_run_wait_maps_mock_suspended_response_to_exit_code() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::{fs::PermissionsExt, net::UnixListener};

    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    let root = home.path().join(".noko/nokoapp");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let token = root.join("operator.token");
    std::fs::write(&token, "a".repeat(64)).unwrap();
    std::fs::set_permissions(token, std::fs::Permissions::from_mode(0o600)).unwrap();
    let listener = UnixListener::bind(root.join("control.sock")).unwrap();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = String::new();
        BufReader::new(stream.try_clone().unwrap())
            .read_line(&mut request)
            .unwrap();
        let request: serde_json::Value = serde_json::from_str(&request).unwrap();
        assert_eq!(request["op"], "instance.run");
        assert_eq!(request["args"]["wait"], true);
        writeln!(stream, "{}", serde_json::json!({"ok": true, "result": {"sessionId":"suspended-session", "status":"suspended", "exitCode":5}})).unwrap();
    });
    let output = run(home.path(), &["instance", "run", "alpha", "--wait"]);
    server.join().unwrap();
    assert_eq!(output.status.code(), Some(5), "{output:?}");
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["status"], "suspended", "{value}");
    assert_eq!(value["exitCode"], 5, "{value}");
}
#[test]
fn instance_executions_respects_limit() {
    let home = test_home();
    fixture(home.path());
    create(home.path(), "alpha");
    let _server = Server::start(home.path());
    let mut sessions = Vec::new();
    for _ in 0..3 {
        let output = success(
            home.path(),
            &[
                "instance",
                "run",
                "alpha",
                "--wait",
                "--timeout-seconds",
                "30",
            ],
        );
        let value: serde_json::Value = serde_json::from_str(&output).unwrap();
        sessions.push(value["sessionId"].as_str().unwrap().to_owned());
    }
    let output = success(
        home.path(),
        &["instance", "executions", "alpha", "--limit", "2"],
    );
    let entries: Vec<serde_json::Value> = serde_json::from_str(&output).unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0]["sessionId"], sessions[2]);
    assert_eq!(entries[1]["sessionId"], sessions[1]);
}
#[test]
#[cfg(unix)]
fn instance_run_wait_reports_failed_workflow() {
    let home = test_home();
    slow_fixture(home.path());
    std::fs::write(home.path().join("slow-codex"), r##"#!/bin/sh
IFS= read -r init || exit 10
printf '%s\n' '{"id":0,"result":{}}'
IFS= read -r initialized || exit 11
IFS= read -r thread || exit 12
printf '%s\n' '{"id":1,"result":{"thread":{"id":"thread-1"}}}'
IFS= read -r turn || exit 13
printf '%s\n' '{"id":2,"result":{"turn":{"id":"turn-1"}}}'
printf '%s\n' '{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"failed"}}}'
"##).unwrap();
    create(home.path(), "alpha");
    let _server = Server::start(home.path());
    let output = run(
        home.path(),
        &[
            "instance",
            "run",
            "alpha",
            "--wait",
            "--timeout-seconds",
            "30",
        ],
    );
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let value: serde_json::Value =
        serde_json::from_slice(&output.stdout).unwrap_or_else(|_| panic!("{output:?}"));
    assert_eq!(value["status"], "failed", "{value}");
    assert_eq!(value["exitCode"], 1, "{value}");
}
#[test]
#[cfg(unix)]
fn instance_executions_and_cancel_via_control_socket() {
    let home = test_home();
    slow_fixture(home.path());
    create(home.path(), "alpha");
    let _server = Server::start(home.path());
    success(home.path(), &["instance", "reload", "alpha"]);
    let launched = success(home.path(), &["instance", "run", "alpha"]);
    let launched: serde_json::Value = serde_json::from_str(&launched).unwrap();
    let session = launched["sessionId"].as_str().unwrap();
    let deadline = Instant::now() + Duration::from_secs(15);
    while !home.path().join("agent-started").exists() {
        assert!(
            Instant::now() < deadline,
            "synthetic agent did not start; server: {}",
            std::fs::read_to_string(home.path().join("test-server.stderr")).unwrap_or_default()
        );
        thread::sleep(Duration::from_millis(25));
    }
    let overlap = run(home.path(), &["instance", "run", "alpha"]);
    assert!(
        !overlap.status.success(),
        "overlap was accepted: {overlap:?}"
    );
    let cancelled = success(
        home.path(),
        &[
            "instance",
            "cancel",
            "alpha",
            "--session",
            session,
            "--reason",
            "test cancellation",
            "--wait",
            "--timeout-seconds",
            "30",
        ],
    );
    let cancelled: serde_json::Value = serde_json::from_str(&cancelled).unwrap();
    assert_eq!(cancelled["status"], "cancelled", "{cancelled}");
    let executions = success(
        home.path(),
        &["instance", "executions", "alpha", "--limit", "10"],
    );
    let executions: serde_json::Value = serde_json::from_str(&executions).unwrap();
    assert!(
        executions
            .as_array()
            .unwrap()
            .iter()
            .any(|entry| entry["sessionId"] == session
                && entry["status"] == "cancelled"
                && entry["reason"] == "test cancellation"),
        "{executions}"
    );

    let launched = success(home.path(), &["instance", "run", "alpha"]);
    let launched: serde_json::Value = serde_json::from_str(&launched).unwrap();
    let session = launched["sessionId"].as_str().unwrap();
    success(
        home.path(),
        &[
            "instance",
            "reload",
            "alpha",
            "--interrupt-running",
            "--wait-idle",
            "--reason",
            "test reload",
            "--timeout-seconds",
            "30",
        ],
    );
    let executions = success(home.path(), &["instance", "executions", "alpha"]);
    let executions: serde_json::Value = serde_json::from_str(&executions).unwrap();
    assert!(
        executions
            .as_array()
            .unwrap()
            .iter()
            .any(|entry| entry["sessionId"] == session && entry["reason"] == "test reload"),
        "{executions}"
    );
}
#[test]
fn instance_invalid_server_option_rejected_exit_2() {
    let home = test_home();
    let output = run(
        home.path(),
        &["instance", "run", "alpha", "--server", "http://example.com"],
    );
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn missing_named_profile_instance_is_reported_before_connecting() {
    let home = test_home();
    let output = run(
        home.path(),
        &["instance", "run", "missing", "--profile", "named"],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("instance_not_found"));
}

#[test]
fn named_profile_local_instance_and_environment_operations() {
    let home = test_home();
    fixture(home.path());
    let _server = Server::start_profile(home.path(), "team");
    success(
        home.path(),
        &[
            "instance",
            "create",
            "alpha",
            "--workflow",
            "fixture",
            "--profile",
            "team",
        ],
    );
    let output = success(
        home.path(),
        &["instance", "run", "alpha", "--wait", "--profile", "team"],
    );
    let output: serde_json::Value = serde_json::from_str(&output).unwrap();
    assert_eq!(output["status"], "completed", "{output}");
    let executions = success(
        home.path(),
        &["instance", "executions", "alpha", "--profile", "team"],
    );
    assert!(
        serde_json::from_str::<serde_json::Value>(&executions)
            .unwrap()
            .as_array()
            .is_some_and(|entries| !entries.is_empty())
    );
    let status = success(
        home.path(),
        &[
            "environment",
            "status",
            "--instance",
            "alpha",
            "--profile",
            "team",
            "--output",
            "json",
        ],
    );
    assert!(serde_json::from_str::<serde_json::Value>(&status).unwrap()["generation"].is_u64());
}

#[test]
fn remote_bootstrap_profile_conflict_exits_one() {
    use std::io::Write;
    use std::net::TcpListener;
    let home = test_home();
    let token = home.path().join("token");
    std::fs::write(&token, "synthetic-token").unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 4096];
        let count = stream.read(&mut request).unwrap();
        assert!(String::from_utf8_lossy(&request[..count]).starts_with("GET /api/v1/bootstrap "));
        let body = r#"{"profile":"other"}"#;
        write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
    });
    let output = run(
        home.path(),
        &[
            "instance",
            "run",
            "alpha",
            "--server",
            &url,
            "--auth-token-file",
            token.to_str().unwrap(),
            "--profile",
            "team",
        ],
    );
    server.join().unwrap();
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("profile_conflict"));
}
