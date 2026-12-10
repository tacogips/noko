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
        .env("NOKO_STATE_DIR", home.join("state"))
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
            .env("NOKO_STATE_DIR", home.path().join("state"))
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

#[test]
fn http_views_enforce_mixed_owner_scopes() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
    use noko_session::{SessionId, SessionSnapshot, SessionStatus};
    use serde_json::json;

    let home = short_socket::home();
    let root = home.path().canonicalize().unwrap();
    let server = Server::start(home);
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
    let app = root.join(".noko/nokoapp");
    let source = root.join("source");
    std::fs::create_dir_all(&source).unwrap();
    std::fs::write(source.join("workflow.json"), r#"{"id":"flow","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"review","nodeId":"n"}],"loop":{"gates":[{"id":"g","stepId":"review"}]}}"#).unwrap();
    let workflows = app.join("workflows");
    let registry_root = workflows.join("temporary-workflows");
    let tmp = app.join("tmp");
    std::fs::create_dir_all(&registry_root).unwrap();
    std::fs::create_dir_all(&tmp).unwrap();
    let state = registry_root.join(".registry-state");
    for path in [state.join("locks"), state.join("transactions")] {
        std::fs::create_dir_all(path).unwrap();
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [&state, &state.join("transactions")] {
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    MutableRegistry::with_history_home(registry_root.clone(), tmp.clone(), app.clone())
        .register("flow", &source, None, &|_| true)
        .unwrap();
    let catalog = Catalog::new(
        root.clone(),
        workflows,
        MutableRegistry::new(registry_root, tmp),
    );
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let pin = bundle.source_pin.unwrap();
    let admission = json!({"workflowSource": {"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&app.join("sessions")).unwrap(),
    );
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
