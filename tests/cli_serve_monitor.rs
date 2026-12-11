#[path = "support/short_socket.rs"]
mod short_socket;

use std::{
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore};

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn wait_until(mut predicate: impl FnMut() -> bool, message: &str, log: &Path) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !predicate() {
        assert!(
            Instant::now() < deadline,
            "{message}: {}",
            std::fs::read_to_string(log).unwrap_or_default()
        );
        thread::sleep(Duration::from_millis(50));
    }
}

fn authority(store: &noko_store_sqlite::SqliteStore, id: &SessionId) -> Option<(i64, i64)> {
    store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT epoch, active FROM workflow_monitor_authority WHERE session_id = ?1",
                    [id.as_str()],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .ok())
        })
        .unwrap()
}

#[test]
fn serve_attaches_cleans_up_and_reattaches_resumed_session() {
    let home = short_socket::home();
    let project = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let workflow = root.join(".noko/workflows/monitor-fixture");
    std::fs::create_dir_all(&workflow).unwrap();
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"monitor-fixture","defaults":{"monitorInstance":{"enabled":true,"intervalSeconds":10}},"nodes":[{"id":"run","kind":"projection"}],"steps":[{"id":"run","nodeId":"run"}]}"#,
    )
    .unwrap();
    let store_path = root.join("sessions");
    std::fs::create_dir(&store_path).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&store_path, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store_path).unwrap(),
    );
    let id = SessionId::new("monitor-synthetic-session").unwrap();
    let now = chrono::Utc::now();
    let mut snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: noko_workflow::model::WorkflowId::new("monitor-fixture").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: serde_json::json!({}),
        recovery_lineage: None,
        metadata: serde_json::json!({}),
    };
    store.save(&snapshot).unwrap();
    store.record_serve_admission(&id).unwrap();
    store.transaction(|tx| {
        tx.connection().execute(
            "INSERT INTO workflow_execution_owners(session_id,owner,workflow_name) VALUES(?1,'test','fixture')",
            [id.as_str()],
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        tx.connection().execute(
            "INSERT INTO workflow_execution_admissions(session_id,version,admission_json) VALUES(?1,1,?2)",
            (id.as_str(), br#"{"monitorPolicy":{"enabled":true,"intervalSeconds":10}}"#.as_slice()),
        ).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        Ok(())
    }).unwrap();
    // The running session keeps the launch policy even if the catalog changes.
    std::fs::write(
        workflow.join("workflow.json"),
        r#"{"id":"monitor-fixture","defaults":{"monitorInstance":{"enabled":false}}}"#,
    )
    .unwrap();
    let log = root.join("serve.log");
    let spawn_server = || {
        let stderr = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log)
            .unwrap();
        Server(
            Command::new(env!("CARGO_BIN_EXE_noko"))
                .args(["serve", "--port", "0", "--session-store"])
                .arg(&store_path)
                .env("HOME", home.path().canonicalize().unwrap())
                .env("NOKO_STATE_DIR", state.path().canonicalize().unwrap())
                .current_dir(&root)
                .stdout(Stdio::null())
                .stderr(Stdio::from(stderr))
                .spawn()
                .unwrap(),
        )
    };
    let mut server = spawn_server();
    let direct_id = SessionId::new("direct-unadmitted-session").unwrap();
    let mut direct_snapshot = snapshot.clone();
    direct_snapshot.session_id = direct_id.clone();
    direct_snapshot.root_session_id = direct_id.clone();
    store.save(&direct_snapshot).unwrap();
    wait_until(
        || authority(&store, &id).is_some_and(|(_, active)| active == 1),
        "serve did not attach the opted-in monitor",
        &log,
    );
    thread::sleep(Duration::from_secs(3));
    assert_eq!(
        authority(&store, &direct_id),
        None,
        "unadmitted session acquired a monitor"
    );
    let crashed_epoch = authority(&store, &id).unwrap().0;
    server.0.kill().unwrap();
    server.0.wait().unwrap();
    assert_eq!(
        authority(&store, &id).unwrap().1,
        1,
        "crash should leave the authority active"
    );
    server = spawn_server();
    wait_until(
        || {
            authority(&store, &id)
                .is_some_and(|(epoch, active)| epoch > crashed_epoch && active == 1)
        },
        "restarted serve did not acquire a fresh epoch after crash",
        &log,
    );
    let first_epoch = authority(&store, &id).unwrap().0;
    snapshot.status = SessionStatus::Completed;
    snapshot.updated_at = chrono::Utc::now();
    store.save(&snapshot).unwrap();
    wait_until(
        || authority(&store, &id).is_some_and(|(_, active)| active == 0),
        "terminal session did not release monitor authority",
        &log,
    );
    snapshot.status = SessionStatus::Running;
    snapshot.updated_at = chrono::Utc::now();
    store.save(&snapshot).unwrap();
    wait_until(
        || authority(&store, &id).is_some_and(|(epoch, active)| epoch > first_epoch && active == 1),
        "resumed session did not acquire a fresh monitor epoch",
        &log,
    );
    assert!(
        Command::new("kill")
            .args(["-INT", &server.0.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    wait_until(
        || server.0.try_wait().unwrap().is_some(),
        "serve did not stop",
        &log,
    );
    assert_eq!(
        authority(&store, &id).unwrap().1,
        0,
        "serve stop did not release authority"
    );
}

#[test]
fn real_serve_launch_attaches_but_concurrent_direct_run_is_ignored() {
    use noko_server::api_keys::{ApiKeyIssue, ApiKeyStore, KeyPurpose};
    use std::{
        io::{Read, Write},
        net::TcpStream,
        os::unix::fs::PermissionsExt,
    };

    let work = tempfile::tempdir().unwrap();
    let serve_home = short_socket::home();
    let direct_home = short_socket::home();
    let root = work.path().canonicalize().unwrap();
    let serve_home_path = serve_home.path().canonicalize().unwrap();
    let direct_home_path = direct_home.path().canonicalize().unwrap();
    let workflow = root.join(".noko/workflows/monitor-live");
    std::fs::create_dir_all(&workflow).unwrap();
    let steps: Vec<_> = (0..26)
        .map(|n| serde_json::json!({"id":format!("step-{n}"),"nodeId":format!("node-{n}")}))
        .collect();
    let nodes: Vec<_> = (0..26)
        .map(|n| serde_json::json!({"id":format!("node-{n}"),"kind":"projection"}))
        .collect();
    let transitions: Vec<_> = (0..25).map(|n| serde_json::json!({"fromStepId":format!("step-{n}"),"target":{"kind":"local","toStepId":format!("step-{}",n+1)}})).collect();
    std::fs::write(workflow.join("workflow.json"), serde_json::to_vec(&serde_json::json!({"id":"monitor-live","defaults":{"monitorInstance":{"enabled":true,"intervalSeconds":900}},"nodes":nodes,"steps":steps,"transitions":transitions})).unwrap()).unwrap();
    let store_path = root.join("sessions");
    std::fs::create_dir(&store_path).unwrap();
    std::fs::set_permissions(&store_path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&store_path).unwrap(),
    );
    let log = root.join("live.log");
    let stderr = std::fs::File::create(&log).unwrap();
    let _server = Server(
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args([
                "serve",
                "--port",
                "0",
                "--monitor-poll-ms",
                "1",
                "--session-store",
            ])
            .arg(&store_path)
            .env("HOME", serve_home_path.as_path())
            .env("NOKO_STATE_DIR", serve_home_path.join("state"))
            .current_dir(&root)
            .stdout(Stdio::null())
            .stderr(Stdio::from(stderr))
            .spawn()
            .unwrap(),
    );
    let config = serve_home_path.as_path().join(".noko/serve-web.json");
    wait_until(|| config.exists(), "serve did not start", &log);
    let address: serde_json::Value =
        serde_json::from_slice(&std::fs::read(config).unwrap()).unwrap();
    let host = address["host"].as_str().unwrap().to_owned();
    let port = address["port"].as_u64().unwrap() as u16;
    let key = ApiKeyStore::new(&serve_home_path.as_path().canonicalize().unwrap())
        .unwrap()
        .issue(
            ApiKeyIssue {
                name: "monitor-test".into(),
                purpose: KeyPurpose::Client,
                worker_id: None,
                scope: noko_graphql::Scope::Operate,
                expires_at: None,
            },
            chrono::Utc::now(),
        )
        .unwrap();
    let token = key.token.as_str().to_owned();
    let direct_log = root.join("direct.log");
    let mut direct = Server(
        Command::new(env!("CARGO_BIN_EXE_noko"))
            .args(["run", "monitor-live", "--from-registry", "--session-store"])
            .arg(&store_path)
            .env("HOME", direct_home_path.as_path())
            .env("NOKO_STATE_DIR", direct_home_path.join("state"))
            .current_dir(&root)
            .stdout(Stdio::from(std::fs::File::create(&direct_log).unwrap()))
            .stderr(Stdio::from(
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(&direct_log)
                    .unwrap(),
            ))
            .spawn()
            .unwrap(),
    );
    let sessions = || {
        store.transaction(|tx| {
        let mut statement = tx.connection().prepare("SELECT s.session_id, a.session_id IS NOT NULL FROM workflow_runtime_snapshots s LEFT JOIN workflow_serve_admissions a ON a.session_id=s.session_id").map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        let rows = statement.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, bool>(1)?))).map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
        rows.collect::<Result<Vec<_>, _>>().map_err(|e| noko_session::StoreError::Backend(e.to_string()))
    }).unwrap()
    };
    wait_until(
        || sessions().iter().any(|(_, admitted)| !admitted),
        "direct run did not start",
        &direct_log,
    );
    let response_path = root.join("graphql-response");
    let request_host = host.clone();
    let request_token = token.clone();
    let request = thread::spawn(move || {
        let body = serde_json::json!({"query": "mutation { executeWorkflow(input: {workflowName: \"monitor-live\"}) { sessionId status } }"}).to_string();
        let mut stream = TcpStream::connect((request_host.as_str(), port)).unwrap();
        write!(stream, "POST /graphql HTTP/1.1\r\nHost: {request_host}:{port}\r\nAuthorization: Bearer {request_token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        let mut response = String::new();
        stream.read_to_string(&mut response).unwrap();
        std::fs::write(response_path, &response).unwrap();
        response
    });
    eprintln!(
        "rows={:?} direct={:?} direct_log={} response={}",
        sessions(),
        direct.0.try_wait().unwrap(),
        std::fs::read_to_string(&direct_log).unwrap_or_default(),
        std::fs::read_to_string(root.join("graphql-response")).unwrap_or_default()
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let rows = sessions();
        if rows.iter().any(|(id, admitted)| {
            *admitted
                && authority(&store, &SessionId::new(id).unwrap())
                    .is_some_and(|(_, active)| active == 1)
        }) && rows.iter().any(|(_, admitted)| !admitted)
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "sessions={rows:?} direct={:?} direct_log={} response={} serve={}",
            direct.0.try_wait().unwrap(),
            std::fs::read_to_string(&direct_log).unwrap_or_default(),
            std::fs::read_to_string(root.join("graphql-response")).unwrap_or_default(),
            std::fs::read_to_string(&log).unwrap_or_default()
        );
        thread::sleep(Duration::from_millis(50));
    }
    let rows = sessions();
    let serve_id = rows
        .iter()
        .find(|(_, admitted)| *admitted)
        .unwrap()
        .0
        .clone();
    let direct_id =
        SessionId::new(&rows.iter().find(|(_, admitted)| !admitted).unwrap().0).unwrap();
    assert!(
        direct.0.try_wait().unwrap().is_none(),
        "direct run must be active: snapshot={:?} log={} serve={}",
        store.load(&direct_id),
        std::fs::read_to_string(&direct_log).unwrap_or_default(),
        std::fs::read_to_string(&log).unwrap_or_default()
    );
    assert_eq!(authority(&store, &direct_id), None);
    let response = request.join().unwrap();
    assert!(
        response.contains("sessionId"),
        "{response}; snapshot: {:?}; direct: {}; serve: {}",
        store.load(&SessionId::new(&serve_id).unwrap()),
        std::fs::read_to_string(&direct_log).unwrap_or_default(),
        std::fs::read_to_string(&log).unwrap_or_default()
    );
    let status = direct.0.wait().unwrap();
    assert!(status.success(), "direct run failed: {status}");
    let query = format!(
        "mutation {{ rerunSession(input: {{workflowId: \"monitor-live\", sessionId: \"{serve_id}\", stepId: \"step-0\"}}) {{ sessionId status }} }}"
    );
    let body = serde_json::json!({"query": query}).to_string();
    let mut stream = TcpStream::connect((host.as_str(), port)).unwrap();
    write!(stream, "POST /graphql HTTP/1.1\r\nHost: {host}:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    assert!(response.contains("scope_insufficient"), "{response}");
}
