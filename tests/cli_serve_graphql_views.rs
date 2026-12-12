#![forbid(unsafe_code)]

#[path = "common/config_db.rs"]
mod config_db;
use config_db::IsolatedNokoEnv;

use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    process::{Child, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

fn run(home: &IsolatedNokoEnv, args: &[&str]) -> Output {
    home.command().args(args).output().unwrap()
}

fn success(home: &IsolatedNokoEnv, args: &[&str]) -> serde_json::Value {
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
    home: IsolatedNokoEnv,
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
    fn start(home: IsolatedNokoEnv) -> Self {
        let mut child = home
            .command()
            .args(["serve", "--port", "0"])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            if let Ok(bytes) = std::fs::read(home.home_dir().join(".noko/serve-web.json"))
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
        let key = ApiKeyStore::new(self.home.home_dir())
            .unwrap()
            .issue(
                ApiKeyIssue {
                    name: "views-test".into(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope: noko_graphql::Scope::Admin,
                    expires_at: None,
                },
                chrono::Utc::now(),
            )
            .unwrap();
        self.graphql_token(query, key.token.as_str())
    }

    fn graphql_token(&self, query: &str, token: &str) -> serde_json::Value {
        let body = serde_json::json!({"query": query}).to_string();
        let mut stream = TcpStream::connect((&*self.host, self.port)).unwrap();
        write!(stream, "POST /graphql HTTP/1.1\r\nHost: {}:{}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", self.host, self.port, token, body.len(), body).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
    }
}

#[test]
fn served_views_match_cli_and_execute_over_loopback() {
    let home = IsolatedNokoEnv::new();
    let root = home.home_dir().to_path_buf();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/run/simple");
    home.register_workflow_path(&fixture);
    let run_result = run(
        &home,
        &[
            "run",
            "simple",
            "--mock-scenario",
            fixture.join("scenario.json").to_str().unwrap(),
        ],
    );
    assert!(
        run_result.status.success(),
        "{}",
        String::from_utf8_lossy(&run_result.stderr)
    );
    let sessions = success(&home, &["session", "list", "--output", "json"]);
    let id = sessions[0]["sessionId"].as_str().unwrap();
    let evidence = success(&home, &["loop", "evidence", id]);

    let flow = root.join("fixture-bundle");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"ok":true}}}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    home.register_workflow_path(&flow);
    let created = run(
        &home,
        &["instance", "create", "alpha", "--workflow", "fixture"],
    );
    assert!(
        created.status.success(),
        "{}",
        String::from_utf8_lossy(&created.stderr)
    );
    let instances = success(&home, &["instance", "list", "--output", "json"]);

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

#[test]
fn http_views_enforce_mixed_owner_scopes() {
    use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
    use noko_session::{SessionId, SessionSnapshot, SessionStatus};
    use serde_json::json;

    let home = IsolatedNokoEnv::new();
    let root = home.home_dir().to_path_buf();
    let key_store = ApiKeyStore::new(&root).unwrap();
    let issue = |name: &str, scope| {
        key_store
            .issue(
                ApiKeyIssue {
                    name: name.into(),
                    purpose: KeyPurpose::Client,
                    worker_id: None,
                    scope,
                    expires_at: None,
                },
                chrono::Utc::now(),
            )
            .unwrap()
    };
    let admin = issue("admin", noko_graphql::Scope::Admin);
    let a = issue("principal-a", noko_graphql::Scope::Operate);
    let b_read = issue("principal-b-read", noko_graphql::Scope::Read);
    let b_operate = issue("principal-b-operate", noko_graphql::Scope::Operate);
    let source = root.join("source");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(source.join("workflow.json"), r#"{"id":"flow","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"review","nodeId":"n"}],"loop":{"gates":[{"id":"g","stepId":"review"}]}}"#).unwrap();
    home.register_workflow_path(&source);
    let admission = json!({"workflowSource": {"originId":"user", "mutableRegistryDigest":"fixture", "definitionRevision":"fixture"}});
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open_db_file(home.database_path()).unwrap(),
    );
    let server = Server::start(home);
    for (name, owner) in [("local", "local-owner"), ("remote", a.record.id.as_str())] {
        let id = SessionId::new(name).unwrap();
        let now = chrono::Utc::now();
        let snapshot = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: noko_workflow::model::WorkflowId::new("flow").unwrap(),
            status: SessionStatus::Completed,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        store
            .create_owned_snapshot_with_admission(&snapshot, owner, "flow", &admission)
            .unwrap();
    }
    for (key, count) in [(&admin, 2), (&a, 1), (&b_read, 0), (&b_operate, 0)] {
        let response = server.graphql_token(
            "{ workflowSessions loopSessions loopWorkflowStats }",
            key.token.as_str(),
        );
        assert!(response.get("errors").is_none(), "{response}");
        let data = &response["data"];
        assert_eq!(
            data["workflowSessions"].as_array().unwrap().len(),
            count,
            "{response}"
        );
        assert_eq!(
            data["loopSessions"].as_array().unwrap().len(),
            count,
            "{response}"
        );
        assert_eq!(data["loopWorkflowStats"]["sessions"], count, "{response}");
        if count == 1 {
            assert_eq!(data["workflowSessions"][0]["sessionId"], "remote");
        }
        if count == 0 {
            for id in ["local", "remote"] {
                for field in [
                    format!("workflowSession(sessionId: \"{id}\")"),
                    format!("sessionProgress(sessionId: \"{id}\")"),
                    format!("sessionHealth(sessionId: \"{id}\")"),
                    format!("loopEvidence(sessionId: \"{id}\")"),
                    format!("loopEvidenceDiff(sessionId: \"{id}\", baselineSessionId: \"{id}\")"),
                ] {
                    let response =
                        server.graphql_token(&format!("{{ {field} }}"), key.token.as_str());
                    assert_eq!(
                        response["errors"][0]["extensions"]["code"], "SESSION_NOT_FOUND",
                        "{field}: {response}"
                    );
                }
            }
        }
    }
}
