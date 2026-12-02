use std::{
    collections::BTreeSet,
    io::{Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    process::{Child, Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};
use tempfile::TempDir;

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", home)
        .current_dir(home)
        .output()
        .unwrap()
}

#[test]
fn serve_help_stdout_exit_0() {
    let home = TempDir::new().unwrap();
    let output = run(home.path(), &["serve", "--help"]);
    assert!(output.status.success());
    assert!(!output.stdout.is_empty());
    assert!(output.stderr.is_empty());
}

#[test]
fn serve_paths_match_catalog() {
    let home = TempDir::new().unwrap();
    let entries: Vec<_> = noko::cli::inventory::cli_inventory()
        .into_iter()
        .filter(|(path, _)| *path == "noko serve" || path.starts_with("noko serve "))
        .collect();
    let paths: BTreeSet<_> = entries.iter().map(|(path, _)| *path).collect();
    assert_eq!(
        paths,
        [
            "noko serve",
            "noko serve status",
            "noko serve health",
            "noko serve overview",
            "noko serve graphql"
        ]
        .into_iter()
        .collect()
    );
    for (path, options) in entries {
        let mut args: Vec<_> = path.split_whitespace().skip(1).collect();
        args.push("--help");
        let output = run(home.path(), &args);
        assert!(
            output.status.success(),
            "{path}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(output.stderr.is_empty());
        let help = String::from_utf8(output.stdout).unwrap();
        for option in options {
            assert!(help.contains(option), "{path}: missing {option}");
        }
    }
}

#[test]
fn serve_rejects_pairing_options_exit_2() {
    let home = TempDir::new().unwrap();
    for option in ["--pairing-address", "--pairing-scope"] {
        let output = run(home.path(), &["serve", option, "value"]);
        assert_eq!(output.status.code(), Some(2));
    }
}

#[test]
fn serve_rejects_before_snapshot() {
    let home = TempDir::new().unwrap();
    for flag in ["--before-snapshot", "--before-snapshot=true"] {
        let output = run(home.path(), &["serve", flag]);
        assert_eq!(output.status.code(), Some(2));
        assert!(String::from_utf8_lossy(&output.stderr).contains("not supported in this release"));
    }
}

struct Server {
    child: Child,
    home: TempDir,
    host: String,
    port: u16,
}
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
impl Server {
    fn start() -> Self {
        Self::start_with(TempDir::new().unwrap(), &[])
    }
    fn start_with(home: TempDir, args: &[&str]) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0"])
            .args(args)
            .env("HOME", home.path())
            .current_dir(home.path())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let config = home.path().join(".noko/serve-web.json");
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            if let Ok(bytes) = std::fs::read(&config)
                && let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes)
                && let (Some(host), Some(port)) = (value["host"].as_str(), value["port"].as_u64())
                && let Ok(port) = u16::try_from(port)
            {
                return Self {
                    child,
                    home,
                    host: host.into(),
                    port,
                };
            }
            if let Some(status) = child.try_wait().unwrap() {
                let mut error = String::new();
                child
                    .stderr
                    .take()
                    .unwrap()
                    .read_to_string(&mut error)
                    .unwrap();
                panic!("server exited {status}: {error}");
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                panic!("server did not become ready");
            }
            thread::sleep(Duration::from_millis(25));
        }
    }
    fn response(&self, path: &str) -> String {
        let mut stream = TcpStream::connect((&*self.host, self.port)).unwrap();
        write!(
            stream,
            "GET {path} HTTP/1.1\r\nHost: {}:{}\r\nConnection: close\r\n\r\n",
            self.host, self.port
        )
        .unwrap();
        let mut result = String::new();
        stream.read_to_string(&mut result).unwrap();
        result
    }
    fn graphql(&self, query: &str) -> serde_json::Value {
        use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
        let key = ApiKeyStore::new(&self.home.path().canonicalize().unwrap())
            .unwrap()
            .issue(
                ApiKeyIssue {
                    name: "test".into(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope: noko_graphql::Scope::Operate,
                    expires_at: None,
                },
                chrono::Utc::now(),
            )
            .unwrap();
        let body = serde_json::json!({"query": query}).to_string();
        let mut stream = TcpStream::connect((&*self.host, self.port)).unwrap();
        write!(stream, "POST /graphql HTTP/1.1\r\nHost: {}:{}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", self.host, self.port, key.token.as_str(), body.len(), body).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
    }
    fn request(&self, path: &str) -> u16 {
        self.response(path)
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse()
            .unwrap()
    }
    fn app_root(&self) -> PathBuf {
        self.home.path().join(".noko/nokoapp")
    }
}

#[test]
fn serve_uses_custom_session_store_and_working_dir() {
    let home = TempDir::new().unwrap();
    let base = home.path().canonicalize().unwrap();
    let store = base.join("s");
    let working_dir = base.join("w");
    std::fs::create_dir(&working_dir).unwrap();
    let server = Server::start_with(
        home,
        &[
            "--session-store",
            store.to_str().unwrap(),
            "--working-dir",
            working_dir.to_str().unwrap(),
        ],
    );
    assert!(store.join(".noko/session-locks").is_dir());
    assert_eq!(server.request("/healthz"), 200);
}

#[test]
fn serve_exposes_server_name_in_authenticated_response() {
    let server = Server::start_with(TempDir::new().unwrap(), &["--server-name", "test-server"]);
    let response = server.graphql("{ __typename }");
    assert_eq!(
        response["extensions"]["origin"]["serverName"],
        "test-server"
    );
}

#[test]
fn serve_resolves_workflow_in_working_directory() {
    let home = TempDir::new().unwrap();
    let working = home.path().join("work");
    let flow = working.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(
        flow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let server = Server::start_with(home, &["--working-dir", working.to_str().unwrap()]);
    let response = server.graphql(r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status } }"#);
    assert!(
        response["data"]["executeWorkflow"]["sessionId"].is_string(),
        "{response}"
    );
}

#[test]
fn serve_without_typesafe_does_not_discover_providers() {
    let home = TempDir::new().unwrap();
    let working = home.path().join("work");
    let flow = working.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(
        flow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let app_root = home.path().join(".noko/nokoapp");
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    // Any provider discovery must fail, making the startup assertion meaningful.
    std::fs::write(app_root.join("providers.json"), "invalid json").unwrap();
    let server = Server::start_with(home, &["--working-dir", working.to_str().unwrap()]);
    assert_eq!(server.request("/healthz"), 200);
    let response = server.graphql(r#"mutation { executeWorkflow(input: {workflowName: "fixture", maxSteps: 1}) { sessionId status } }"#);
    assert!(
        response["data"]["executeWorkflow"]["sessionId"].is_string(),
        "{response}"
    );
}

#[test]
fn serve_uses_custom_web_root() {
    let home = TempDir::new().unwrap();
    let web_root = home.path().join("web");
    std::fs::create_dir(&web_root).unwrap();
    std::fs::write(web_root.join("index.html"), "custom page").unwrap();
    let web_root = web_root.canonicalize().unwrap();
    let server = Server::start_with(home, &["--web-root", web_root.to_str().unwrap()]);
    let response = server.response("/");
    assert_eq!(response.split_whitespace().nth(1), Some("200"));
    assert_eq!(response.split_once("\r\n\r\n").unwrap().1, "custom page");
}

#[test]
fn serve_has_no_pairing_or_worker_routes() {
    let server = Server::start();
    assert_eq!(server.request("/api/v1/pairing/redeem"), 404);
    assert_eq!(server.request("/distributed/v1/worker"), 404);
}

#[cfg(unix)]
#[test]
fn serve_binds_control_and_plugin_sockets_0600() {
    use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
    let server = Server::start();
    for socket in [
        server.app_root().join("control.sock"),
        server.app_root().join("plugin/plugin-api.sock"),
    ] {
        let metadata = std::fs::symlink_metadata(&socket).unwrap();
        assert!(metadata.file_type().is_socket());
        assert_eq!(metadata.permissions().mode() & 0o777, 0o600);
        let parent = std::fs::metadata(socket.parent().unwrap()).unwrap();
        assert_eq!(parent.permissions().mode() & 0o777, 0o700);
        assert_eq!(parent.uid(), noko_fsafe::current_euid());
    }
    assert_eq!(
        std::fs::metadata(server.home.path().join(".noko/serve-web.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    assert_eq!(
        std::fs::metadata(server.app_root().join("operator.token"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[test]
fn serve_health_probe_against_running_server() {
    let server = Server::start();
    let output = run(server.home.path(), &["serve", "health"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[cfg(unix)]
#[test]
fn serve_sigint_exits_0() {
    let mut server = Server::start();
    assert!(
        Command::new("kill")
            .args(["-INT", &server.child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(status) = server.child.try_wait().unwrap() {
            assert_eq!(status.code(), Some(0));
            assert!(!server.home.path().join(".noko/serve-web.json").exists());
            break;
        }
        assert!(Instant::now() < deadline, "server did not exit");
        thread::sleep(Duration::from_millis(25));
    }
}
