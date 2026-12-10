#[path = "support/short_socket.rs"]
mod short_socket;

use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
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

fn success(home: &Path, args: &[&str]) -> serde_json::Value {
    let result = run(home, args);
    assert!(
        result.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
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
    fn start(home: TempDir) -> Self {
        let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["serve", "--port", "0"])
            .env("HOME", home.path().canonicalize().unwrap())
            .current_dir(home.path().canonicalize().unwrap())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            if let Ok(bytes) = std::fs::read(home.path().join(".noko/serve-web.json"))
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

    fn graphql(&self, query: &str) -> serde_json::Value {
        use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
        let key = ApiKeyStore::new(&self.home.path().canonicalize().unwrap())
            .unwrap()
            .issue(
                ApiKeyIssue {
                    name: "views-test".into(),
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
}

#[test]
fn served_views_match_cli_and_execute_over_loopback() {
    let home = short_socket::home();
    let root = home.path().canonicalize().unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    let run_result = run(
        &root,
        &[
            "run",
            fixture.to_str().unwrap(),
            "--mock-scenario",
            fixture.join("scenario.json").to_str().unwrap(),
        ],
    );
    assert!(
        run_result.status.success(),
        "{}",
        String::from_utf8_lossy(&run_result.stderr)
    );
    let sessions = success(&root, &["session", "list", "--output", "json"]);
    let id = sessions[0]["sessionId"].as_str().unwrap();
    let evidence = success(&root, &["loop", "evidence", id]);

    let flow = root.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let created = run(
        &root,
        &["instance", "create", "alpha", "--workflow", "fixture"],
    );
    assert!(
        created.status.success(),
        "{}",
        String::from_utf8_lossy(&created.stderr)
    );
    let instances = success(&root, &["instance", "list", "--output", "json"]);

    let server = Server::start(home);
    let query = format!(
        r#"{{ loopEvidence(sessionId: "{id}") loopSessions loopWorkflowStats loopEvidenceDiff(sessionId: "{id}", baselineSessionId: "{id}") workflowSessions workflowSession(sessionId: "{id}") sessionProgress(sessionId: "{id}") sessionHealth(sessionId: "{id}") workflowInstances workflowInstance(identity: "alpha") }}"#
    );
    let response = server.graphql(&query);
    assert!(response.get("errors").is_none(), "{response}");
    let data = &response["data"];
    assert_eq!(data["workflowSessions"], sessions);
    assert_eq!(data["loopEvidence"], evidence);
    assert_eq!(data["workflowInstances"], instances["instances"]);
    let launched = server.graphql(
        r#"mutation { executeWorkflow(input: {workflowName: "fixture", instanceIdentity: "alpha"}) { sessionId status } }"#,
    );
    assert!(launched.get("errors").is_none(), "{launched}");
    assert!(
        launched["data"]["executeWorkflow"]["sessionId"].is_string(),
        "{launched}"
    );
    for field in [
        "loopSessions",
        "loopWorkflowStats",
        "loopEvidenceDiff",
        "workflowSession",
        "sessionProgress",
        "sessionHealth",
        "workflowInstance",
    ] {
        assert!(!data[field].is_null(), "{field}: {response}");
    }

    for mutation in [
        r#"mutation { createWorkflowInstance(input: {identity: "beta", workflow: "fixture"}) }"#,
        r#"mutation { updateWorkflowInstance(input: {identity: "beta", displayName: "Updated"}) }"#,
        r#"mutation { deleteWorkflowInstance(identity: "beta") }"#,
    ] {
        let response = server.graphql(mutation);
        assert!(response.get("errors").is_none(), "{mutation}: {response}");
    }
}
