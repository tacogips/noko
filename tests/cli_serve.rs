#[path = "support/short_socket.rs"]
mod short_socket;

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
    let home = home.canonicalize().unwrap();
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(args)
        .env("HOME", &home)
        .env("NOKO_STATE_DIR", home.join(".noko"))
        .current_dir(&home)
        .output()
        .unwrap()
}

#[test]
fn serve_help_stdout_exit_0() {
    let home = short_socket::home();
    let output = run(home.path(), &["serve", "--help"]);
    assert!(output.status.success());
    assert!(!output.stdout.is_empty());
    assert!(output.stderr.is_empty());
}

#[test]
fn serve_paths_match_catalog() {
    let home = short_socket::home();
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
    let home = short_socket::home();
    for option in ["--pairing-address", "--pairing-scope"] {
        let output = run(home.path(), &["serve", option, "value"]);
        assert_eq!(output.status.code(), Some(2));
    }
}

#[test]
fn serve_rejects_before_snapshot() {
    let home = short_socket::home();
    for flag in ["--before-snapshot", "--before-snapshot=true"] {
        let output = run(home.path(), &["serve", flag]);
        assert_eq!(output.status.code(), Some(2));
        assert!(String::from_utf8_lossy(&output.stderr).contains(
            "--before-snapshot pages workflow snapshot history; use noko workflow versions --before-snapshot"
        ));
    }
}

#[test]
fn serve_rejects_invalid_profile_names() {
    let home = short_socket::home();
    for name in ["..", "bad/name", "bad name"] {
        let output = run(home.path(), &["serve", "--profile", name]);
        assert_eq!(output.status.code(), Some(2));
        assert!(String::from_utf8_lossy(&output.stderr).contains("invalid profile"));
    }
}

#[test]
fn serve_named_profile_creates_private_control_state() {
    let server = Server::start_with(short_socket::home(), &["--profile", "team"]);
    let root = server.app_root();
    assert!(root.join("profiles/team/control.sock").exists());
    assert!(root.join("profiles/team/operator.token").exists());
    assert_eq!(
        std::fs::read_to_string(root.join("active-profile")).unwrap(),
        "team"
    );
}

#[test]
fn default_server_mounts_overview_passkeys_and_bootstrap() {
    let server = Server::start();
    let overview = server.response("/overview");
    assert!(overview.starts_with("HTTP/1.1 200"), "{overview}");
    let overview_body: serde_json::Value =
        serde_json::from_str(overview.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(overview_body["instances"], 0);
    assert_eq!(overview_body["activeInstances"], 0);
    let status = server.response("/api/v1/auth/status");
    assert!(status.starts_with("HTTP/1.1 200"), "{status}");
    let status_body: serde_json::Value =
        serde_json::from_str(status.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(status_body["method"], "passkey");
    assert_eq!(status_body["status"], "signed-out");
    assert_eq!(
        status_body["origin"],
        format!("http://localhost:{}", server.port)
    );
    let bootstrap = server.response("/api/v1/bootstrap");
    assert!(bootstrap.starts_with("HTTP/1.1 200"), "{bootstrap}");
    let body: serde_json::Value =
        serde_json::from_str(bootstrap.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(body["profile"], "default");
    assert!(
        body["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c == "workflows")
    );
    assert!(!body["csrfToken"].as_str().unwrap().is_empty());

    let mut stream = TcpStream::connect((&*server.host, server.port)).unwrap();
    write!(
        stream,
        "GET /api/v1/auth/status HTTP/1.1\r\nHost: localhost:{}\r\nConnection: close\r\n\r\n",
        server.port
    )
    .unwrap();
    let mut local_status = String::new();
    stream.read_to_string(&mut local_status).unwrap();
    assert!(local_status.starts_with("HTTP/1.1 200"), "{local_status}");

    let mut cross_origin = TcpStream::connect((&*server.host, server.port)).unwrap();
    write!(cross_origin, "POST /api/v1/auth/login/options HTTP/1.1\r\nHost: localhost:{}\r\nOrigin: http://127.0.0.1:{}\r\nX-Noko-CSRF: {}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}", server.port, server.port, body["csrfToken"].as_str().unwrap()).unwrap();
    let mut rejected = String::new();
    cross_origin.read_to_string(&mut rejected).unwrap();
    assert!(rejected.starts_with("HTTP/1.1 403"), "{rejected}");
}

#[test]
fn default_server_overview_tracks_live_instance_inventory() {
    let home = short_socket::home();
    let flow = home.path().join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let server = Server::start_with(home, &[]);
    let before = server.response("/overview");
    let body: serde_json::Value =
        serde_json::from_str(before.split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(body["instances"], 0);
    let created = run(
        server.home.path(),
        &["instance", "create", "one", "--workflow", "fixture"],
    );
    assert!(created.status.success(), "{created:?}");
    let after = server.response("/overview");
    assert!(after.starts_with("HTTP/1.1 503"), "{after}");
}

#[test]
fn unavailable_passkey_store_does_not_disable_server() {
    let home = short_socket::home();
    let credentials = home.path().join(".noko/web-auth");
    std::fs::create_dir_all(&credentials).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for directory in [home.path().join(".noko"), credentials.clone()] {
            std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    let path = credentials.join("credentials.json");
    std::fs::write(&path, b"invalid").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let server = Server::start_with(home, &[]);
    assert_eq!(server.request("/healthz"), 200);
    assert_eq!(server.request("/api/v1/auth/status"), 503);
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
        Self::start_with(short_socket::home(), &[])
    }
    fn start_with(home: TempDir, args: &[&str]) -> Self {
        let canonical_home = home.path().canonicalize().unwrap();
        let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0"])
            .args(args)
            .env("HOME", &canonical_home)
            .env("NOKO_STATE_DIR", canonical_home.join(".noko"))
            .current_dir(&canonical_home)
            .stdout(Stdio::piped())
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
    let home = short_socket::home();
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
    let server = Server::start_with(short_socket::home(), &["--server-name", "test-server"]);
    let response = server.graphql("{ __typename }");
    assert_eq!(
        response["extensions"]["origin"]["serverName"],
        "test-server"
    );
}

#[test]
fn serve_resolves_workflow_in_working_directory() {
    let home = short_socket::home();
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
    let home = short_socket::home();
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
fn serve_accepts_openrouter_decisions_provider() {
    use noko_modelcatalog::{
        DecisionEngine, EnvVarName, ExecutionBackend, FileProviderRegistry, ProviderId,
        ProviderInstance, ProviderKind,
    };
    let home = short_socket::home();
    let working = home.path().join("work");
    let flow = working.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(
        flow.join("workflow.json"),
        r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/typesafe-decision","version":"1","config":{}}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    ).unwrap();
    let app_root = home.path().join(".noko/nokoapp");
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let registry = FileProviderRegistry::open(&app_root).unwrap();
    registry
        .save(ProviderInstance {
            label: None,
            id: ProviderId::parse("decision-provider").unwrap(),
            driver: ExecutionBackend::OpenRouter,
            kind: ProviderKind::DecisionEngine {
                engine: DecisionEngine::OpenRouterDecisions,
                question_kinds: vec!["Noul".into()],
                api_key_env: EnvVarName::parse("OPENROUTER_API_KEY").unwrap(),
            },
            env: vec![],
            custom_models: vec![],
        })
        .unwrap();
    let server = Server::start_with(home, &["--working-dir", working.to_str().unwrap()]);
    assert_eq!(server.request("/healthz"), 200);
}

#[test]
fn serve_uses_custom_web_root() {
    let home = short_socket::home();
    let web_root = home.path().join("web");
    std::fs::create_dir(&web_root).unwrap();
    std::fs::write(web_root.join("index.html"), "custom page").unwrap();
    let web_root = web_root.canonicalize().unwrap();
    let server = Server::start_with(home, &["--web-root", web_root.to_str().unwrap()]);
    let response = server.response("/");
    assert_eq!(response.split_whitespace().nth(1), Some("200"));
    assert!(
        response
            .split_once("\r\n\r\n")
            .unwrap()
            .1
            .contains("custom page")
    );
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

#[test]
fn csrf_token_bootstrap_protects_browser_mutations_and_is_process_local() {
    use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
    fn start() -> Server {
        let home = short_socket::home();
        let root = home.path().join("web");
        std::fs::create_dir(&root).unwrap();
        std::fs::write(
            root.join("index.html"),
            "<html><head></head><body>web</body></html>",
        )
        .unwrap();
        let root = root.canonicalize().unwrap();
        Server::start_with(home, &["--web-root", root.to_str().unwrap()])
    }
    fn token(server: &Server) -> String {
        let response = server.response("/");
        response
            .split("<meta name=\"noko-csrf\" content=\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap()
            .to_owned()
    }
    fn post(server: &Server, key: Option<&str>, csrf: &str) -> u16 {
        let authorization = key.map_or_else(String::new, |key| {
            format!("Authorization: Bearer {key}\r\n")
        });
        let body = r#"{"query":"mutation { deleteMutableWorkflow(input:{target:{workflowId:\"missing-csrf-fixture\"}}){accepted} }"}"#;
        let mut stream = TcpStream::connect((&*server.host, server.port)).unwrap();
        write!(stream, "POST /graphql HTTP/1.1\r\nHost: {}:{}\r\nOrigin: http://{}:{}\r\n{}{}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", server.host, server.port, server.host, server.port, authorization, csrf, body.len(), body).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        response.split_whitespace().nth(1).unwrap().parse().unwrap()
    }
    let mut first = start();
    let second = start();
    let secret = token(&first);
    assert_eq!(secret.len(), 64);
    assert_ne!(secret, token(&second));
    let key = ApiKeyStore::new(&first.home.path().canonicalize().unwrap())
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
    assert_eq!(post(&first, None, ""), 403);
    assert_eq!(
        post(&first, None, &format!("X-Noko-CSRF: {secret}\r\n")),
        401
    );
    assert_eq!(post(&first, Some(key.token.as_str()), ""), 403);
    assert_eq!(
        post(
            &first,
            Some(key.token.as_str()),
            &format!("X-Noko-CSRF: {secret}\r\n")
        ),
        200
    );
    assert_eq!(
        post(
            &first,
            Some(key.token.as_str()),
            &format!("X-Riela-CSRF: {secret}\r\n")
        ),
        200
    );
    first.child.kill().unwrap();
    first.child.wait().unwrap();
    let mut stdout = String::new();
    first
        .child
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut stdout)
        .unwrap();
    assert!(!stdout.contains(&secret));
    let mut stderr = String::new();
    first
        .child
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut stderr)
        .unwrap();
    assert!(!stderr.contains(&secret));
    let logs = first.app_root().join("logs");
    if logs.exists() {
        for entry in std::fs::read_dir(logs).unwrap().flatten() {
            if let Ok(contents) = std::fs::read_to_string(entry.path()) {
                assert!(!contents.contains(&secret));
            }
        }
    }
}

#[test]
fn serve_probes_work_for_loopback_ipv6_and_wildcard() {
    for host in ["127.0.0.1", "::1", "0.0.0.0"] {
        let home = short_socket::home();
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
        let result = run(
            home.path(),
            &[
                "run",
                fixture.to_str().unwrap(),
                "--mock-scenario",
                fixture.join("scenario.json").to_str().unwrap(),
            ],
        );
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let listing = run(home.path(), &["session", "list", "--output", "json"]);
        assert!(listing.status.success());
        let sessions: serde_json::Value = serde_json::from_slice(&listing.stdout).unwrap();
        let id = sessions[0]["sessionId"].as_str().unwrap();
        let server = Server::start_with(home, &["--host", host]);
        for operation in ["status", "health", "overview", "graphql"] {
            let output = run(server.home.path(), &["serve", operation]);
            assert!(
                output.status.success(),
                "{host} {operation}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
        let dial = if host == "0.0.0.0" { "127.0.0.1" } else { host };
        let authority = std::net::SocketAddr::new(dial.parse().unwrap(), server.port);
        let body = r#"{"query":"{ __typename }"}"#;
        let mut stream = TcpStream::connect(authority).unwrap();
        write!(stream, "POST /graphql HTTP/1.1\r\nHost: {authority}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        assert!(response.starts_with("HTTP/1.1 401"), "{host}: {response}");
        let config: serde_json::Value = serde_json::from_slice(
            &std::fs::read(server.home.path().join(".noko/serve-web.json")).unwrap(),
        )
        .unwrap();
        let token = config["probe_token"].as_str().unwrap();
        for (query, list) in [
            ("{ workflowSessions }".to_owned(), true),
            (format!("{{ workflowSession(sessionId: \"{id}\") }}"), false),
        ] {
            let body = serde_json::json!({"query": query}).to_string();
            let mut stream = TcpStream::connect(authority).unwrap();
            write!(stream, "POST /graphql HTTP/1.1\r\nHost: {authority}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
            let mut response = String::new();
            stream.read_to_string(&mut response).unwrap();
            let value: serde_json::Value =
                serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap();
            if list {
                assert_eq!(
                    value["data"]["workflowSessions"],
                    serde_json::json!([]),
                    "{value}"
                );
            } else {
                assert_eq!(
                    value["errors"][0]["extensions"]["code"], "SESSION_NOT_FOUND",
                    "{value}"
                );
            }
        }
    }
}

#[cfg(unix)]
#[test]
fn graphql_probe_rejects_non_loopback_and_private_state_is_required() {
    use std::os::unix::fs::PermissionsExt;
    let home = short_socket::home();
    let dir = home.path().join(".noko");
    std::fs::create_dir(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.join("serve-web.json");
    std::fs::write(
        &path,
        r#"{"host":"192.0.2.1","port":1234,"probe_token":"synthetic-secret"}"#,
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let output = run(home.path(), &["serve", "graphql"]);
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("local GraphQL probing requires a loopback or wildcard listener")
    );
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!run(home.path(), &["serve", "health"]).status.success());
}
