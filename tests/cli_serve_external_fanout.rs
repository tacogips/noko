#[path = "support/isolated_home.rs"]
mod isolated_home;

use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn workflow(directory: &Path, name: &str, value: serde_json::Value) {
    let dir = directory.join(name);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), value.to_string()).unwrap();
}

#[cfg(unix)]
fn secure_fixture(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let metadata = std::fs::metadata(path).unwrap();
    let mode = if metadata.is_dir() { 0o700 } else { 0o600 };
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    if metadata.is_dir() {
        for entry in std::fs::read_dir(path).unwrap() {
            secure_fixture(&entry.unwrap().path());
        }
    }
}

fn graphql(host: &str, port: u16, token: &str, body: &str) -> serde_json::Value {
    let mut stream = TcpStream::connect((host, port)).unwrap();
    write!(stream, "POST /graphql HTTP/1.1\r\nHost: {host}:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
}

fn start_server(root: &Path) -> (Server, String, u16) {
    let child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .args(["serve", "--port", "0", "--working-dir"])
        .arg(root)
        .env("HOME", root)
        .env("NOKO_STATE_DIR", root.join(".noko"))
        .current_dir(root)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut server = Server(child);
    let config = root.join(".noko/serve-web.json");
    let deadline = Instant::now() + Duration::from_secs(90);
    let (host, port) = loop {
        if let Ok(bytes) = std::fs::read(&config)
            && let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes)
            && let (Some(host), Some(port)) = (value["host"].as_str(), value["port"].as_u64())
            && let Ok(port) = u16::try_from(port)
        {
            break (host.to_owned(), port);
        }
        if let Some(status) = server.0.try_wait().unwrap() {
            let mut error = String::new();
            server
                .0
                .stderr
                .take()
                .unwrap()
                .read_to_string(&mut error)
                .unwrap();
            panic!("server exited {status}: {error}");
        }
        assert!(Instant::now() < deadline, "server did not become ready");
        thread::sleep(Duration::from_millis(25));
    };
    (server, host, port)
}

fn run_external_fanout(nested: bool) {
    use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};

    let home = isolated_home::socket_root();
    let root = home.path().canonicalize().unwrap();
    let project_workflows = root.join(".noko/workflows");
    let app_root = root.join(".noko/nokoapp");
    let user_home = app_root.join("workflows");
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    workflow(
        &project_workflows,
        "parent",
        serde_json::json!({
            "id":"parent",
            "nodes":[
                {"id":"source","kind":"projection"},
                {"id":"join","kind":"projection"}
            ],
            "steps":[{"id":"source","nodeId":"source"},{"id":"join","nodeId":"join"}],
            "transitions":[{"fromStepId":"source","target":{"kind":"fanout","targetStepId":"worker","joinStepId":"join","externalWorkflowId":"worker","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":"collect-all","concurrency":1}}}]
        }),
    );
    let worker = if nested {
        serde_json::json!({
            "id":"worker",
            "nodes":[
                {"id":"worker","kind":"projection"},
                {"id":"worker_join","kind":"projection"}
            ],
            "steps":[{"id":"worker","nodeId":"worker"},{"id":"worker_join","nodeId":"worker_join"}],
            "transitions":[{"fromStepId":"worker","target":{"kind":"fanout","targetStepId":"leaf","joinStepId":"worker_join","externalWorkflowId":"leaf","fanoutDecl":{"groupId":"nested","itemsFrom":"/fanout/item/items","failurePolicy":"collect-all","concurrency":1}}}]
        })
    } else {
        serde_json::json!({
            "id":"worker",
            "nodes":[{"id":"worker","kind":"projection"}],
            "steps":[{"id":"worker","nodeId":"worker"}]
        })
    };
    workflow(&user_home.join("workflows"), "worker", worker);
    if nested {
        workflow(
            &user_home.join("workflows"),
            "leaf",
            serde_json::json!({
                "id":"leaf",
                "nodes":[{"id":"leaf","kind":"projection"}],
                "steps":[{"id":"leaf","nodeId":"leaf"}]
            }),
        );
    }
    let key = ApiKeyStore::new(&root)
        .unwrap()
        .issue(
            ApiKeyIssue {
                name: "external-fanout-test".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: noko_graphql::Scope::Operate,
                expires_at: None,
            },
            chrono::Utc::now(),
        )
        .unwrap();
    // Provision the user-scope origin before the server admits requests.
    let catalog = noko_registry::catalog::Catalog::new(
        root.clone(),
        user_home.clone(),
        noko_registry::mutable::MutableRegistry::new(
            user_home.join("temporary-workflows"),
            app_root.join("tmp"),
        ),
    );
    for name in if nested {
        &["worker", "leaf"][..]
    } else {
        &["worker"][..]
    } {
        let query = noko_registry::catalog::WorkflowQuery {
            name: (*name).into(),
            scope: noko_registry::catalog::WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        };
        let (entry, bundle) = catalog.load_resolved(&query).unwrap();
        let definition =
            noko_workflow::model::WorkflowDefinition::materialize(bundle.workflow).unwrap();
        let digest = noko_runner::runner::fanout::external::callee_digest(
            &definition,
            &bundle.node_payloads,
        );
        catalog
            .owner_store()
            .bind_owner(&entry.candidate.origin_id, &key.record.id, &digest)
            .unwrap();
    }
    #[cfg(unix)]
    secure_fixture(&root.join(".noko"));
    let (_server, host, port) = start_server(&root);
    let items = if nested {
        serde_json::json!([{ "items": ["leaf"] }])
    } else {
        serde_json::json!(["first"])
    };
    let body = serde_json::json!({"query":"mutation($items: JSON!) { executeWorkflow(input: {workflowName: \"parent\", runtimeVariables: {items: $items}}) { sessionId status } }", "variables": {"items": items}}).to_string();
    let value = graphql(&host, port, key.token.as_str(), &body);
    assert_eq!(
        value["data"]["executeWorkflow"]["status"], "completed",
        "{value}"
    );
    assert!(
        value["data"]["executeWorkflow"]["sessionId"].is_string(),
        "{value}"
    );
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&app_root.join("sessions")).unwrap(),
    );
    let session = noko_session::SessionId::new(
        value["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let worker_pins =
        noko_session::NestedInvocationStore::list_by_parent(&store, &session).unwrap();
    assert_eq!(worker_pins.len(), 1, "authorized worker must be pinned");
    if nested {
        let leaf_pins = noko_session::NestedInvocationStore::list_by_parent(
            &store,
            &worker_pins[0].reservation.child_session_id,
        )
        .unwrap();
        assert_eq!(leaf_pins.len(), 1, "nested leaf must be pinned");
    }
    let foreign_key = ApiKeyStore::new(&root)
        .unwrap()
        .issue(
            ApiKeyIssue {
                name: "external-fanout-foreign".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: noko_graphql::Scope::Operate,
                expires_at: None,
            },
            chrono::Utc::now(),
        )
        .unwrap();
    let counts = || {
        store
            .transaction(|tx| {
                let connection = tx.connection();
                let sessions: i64 = connection
                    .query_row(
                        "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                        [],
                        |row| row.get(0),
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                let invocations: i64 = connection
                    .query_row(
                        "SELECT COUNT(*) FROM workflow_nested_invocations",
                        [],
                        |row| row.get(0),
                    )
                    .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                Ok((sessions, invocations))
            })
            .unwrap()
    };
    let before = counts();
    let denied = graphql(&host, port, foreign_key.token.as_str(), &body);
    assert!(
        denied["errors"]
            .to_string()
            .contains("external_callee_unauthorized"),
        "{denied}"
    );
    assert!(denied["data"]["executeWorkflow"].is_null(), "{denied}");
    assert_eq!(
        counts(),
        before,
        "denied request persisted a session or nested invocation"
    );
}

#[test]
fn cli_serve_external_fanout_launches_with_authenticated_token() {
    run_external_fanout(false);
}

#[test]
fn cli_serve_external_fanout_nested_pins() {
    run_external_fanout(true);
}
