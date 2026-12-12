#![cfg(unix)]
#![forbid(unsafe_code)]

mod common;
mod work_task_support;

use async_graphql::{EmptySubscription, Request, Schema, Variables};
use common::config_db::IsolatedNokoEnv;
use noko_graphql::{
    handover::{
        HandoverMutation, HandoverPlacement, HandoverPrincipalPolicy, HandoverQuery,
        HostTaskHandoverProvider, RuntimeHandoverHost,
    },
    registry::RegistryPrincipal,
};
use std::{
    num::NonZeroUsize,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use wiremock::{
    Mock, MockServer, Request as WireRequest, Respond, ResponseTemplate, matchers::method,
};
use work_task_support::seed_store;

const TOKEN: &str = "synthetic-test-bearer-value";
type TestSchema = Schema<HandoverQuery, HandoverMutation, EmptySubscription>;
type SeenRequests = Arc<Mutex<Vec<(String, String)>>>;

struct GraphqlResponder {
    corrupt_host: bool,
    snapshot_before_failure: Option<PathBuf>,
    schema: TestSchema,
    seen: SeenRequests,
}
impl Respond for GraphqlResponder {
    fn respond(&self, request: &WireRequest) -> ResponseTemplate {
        let auth = request
            .headers
            .get("authorization")
            .map(|v| v.to_str().unwrap_or_default())
            .unwrap_or_default()
            .to_owned();
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        let query = body["query"].as_str().unwrap().to_owned();
        self.seen
            .lock()
            .unwrap()
            .push((auth.clone(), query.clone()));
        if auth != format!("Bearer {TOKEN}") {
            return ResponseTemplate::new(401);
        }
        let is_takeover = query.contains("takeoverTask");
        let schema = self.schema.clone();
        let variables = body["variables"].clone();
        let response = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            runtime.block_on(
                schema.execute(
                    Request::new(query)
                        .variables(Variables::from_json(variables))
                        .data(RegistryPrincipal {
                            id: "actor".into(),
                            locally_trusted: false,
                            authoring: false,
                        }),
                ),
            )
        })
        .join()
        .unwrap();
        let mut body = serde_json::to_value(response).unwrap();
        if self.corrupt_host && is_takeover {
            if let Some(path) = &self.snapshot_before_failure {
                let session = body["data"]["takeoverTask"]["sessionId"].as_str().unwrap();
                let id = noko_session::model::SessionId::new(session).unwrap();
                let now = chrono::Utc::now();
                let snapshot = noko_session::model::SessionSnapshot {
                    session_id: id.clone(),
                    root_session_id: id,
                    parent_session_id: None,
                    workflow_id: noko_workflow::model::WorkflowId::new("fixture").unwrap(),
                    status: noko_session::model::SessionStatus::Running,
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
                let db = noko_store_sqlite::SqliteStore::from_database(
                    noko_store_sqlite::schema::open(path).unwrap(),
                );
                db.immediate_transaction(|tx| noko_store_sqlite::session::save(tx, &snapshot))
                    .unwrap();
            }
            body["data"]["takeoverTask"]["hostId"] = serde_json::Value::Null;
        }
        ResponseTemplate::new(200).set_body_json(body)
    }
}

async fn server(store: &Path, corrupt_host: bool) -> (MockServer, SeenRequests) {
    server_with_snapshot(store, corrupt_host, false).await
}

async fn server_with_snapshot(
    store: &Path,
    corrupt_host: bool,
    insert_snapshot: bool,
) -> (MockServer, SeenRequests) {
    let db = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(store).unwrap(),
    ));
    let host = Arc::new(
        RuntimeHandoverHost::new(
            vec![HandoverPrincipalPolicy {
                principal_id: "actor".into(),
                tasks: ["task-1".to_owned()].into_iter().collect(),
                placement: HandoverPlacement {
                    host_id: "remote-host".into(),
                    traits: vec!["interactive".into()],
                    backend: None,
                    model: None,
                },
            }],
            NonZeroUsize::new(2).unwrap(),
            NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    let provider = Arc::new(HostTaskHandoverProvider::new(
        store.to_owned(),
        db,
        host,
        Arc::new(noko_clock::SystemClock),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .respond_with(GraphqlResponder {
            schema,
            corrupt_host,
            snapshot_before_failure: insert_snapshot.then(|| store.to_owned()),
            seen: seen.clone(),
        })
        .mount(&server)
        .await;
    (server, seen)
}
fn seeded(env: &IsolatedNokoEnv, handovers: usize) -> PathBuf {
    let store = seed_store(env.root(), true, handovers);
    let database = store.join("runtime-message-log.sqlite");
    let config = env.default_config_toml().replace(
        &format!(
            "database = {:?}",
            env.database_path().to_string_lossy().as_ref()
        ),
        &format!("database = {:?}", database.to_string_lossy().as_ref()),
    );
    env.set_config(&config);
    let db = noko_store_sqlite::schema::open(&store).unwrap();
    let payload: String = db
        .connection()
        .query_row(
            "SELECT payload_json FROM work_tasks WHERE id='task-1'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    let mut task: noko_work::task::Task = serde_json::from_str(&payload).unwrap();
    if let Some(noko_work::model::TaskPlan::Workflow { workflow }) = &mut task.plan {
        workflow.workflow_definition_dir = None;
    }
    db.connection()
        .execute(
            "UPDATE work_tasks SET payload_json=?1 WHERE id='task-1'",
            [serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
    store
}

fn run_handover(env: &IsolatedNokoEnv) -> String {
    for path in [
        work_task_support::GRAND,
        work_task_support::CALLEE,
        "fixture",
    ] {
        let path = env.root().join(path);
        if path.exists() {
            env.register_workflow_path(&path);
        }
    }
    let output = env
        .command()
        .args(["task", "run", "task-1"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(5), "{output:?}");
    let text = String::from_utf8(output.stdout).unwrap();
    let value: serde_json::Value = text
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|value| value["handoverId"].is_string())
        .unwrap();
    value["handoverId"].as_str().unwrap().to_owned()
}

fn invoke(env: &IsolatedNokoEnv, endpoint: &str, args: &[&str]) -> std::process::Output {
    env.command()
        .env("SYNTH", TOKEN)
        .args(args)
        .args(["--endpoint", endpoint, "--auth-token-env", "SYNTH"])
        .output()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn snapshotless_failure_is_immediately_reclaimable() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let (bad, _) = server(&store, true).await;
    let first = invoke(
        &root,
        &bad.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert!(!first.status.success());
    let first_error = String::from_utf8_lossy(&first.stderr);
    assert!(
        first_error.contains("invalid handover response"),
        "{first_error}"
    );
    assert!(
        !first_error.contains("failed to release attempt"),
        "{first_error}"
    );
    let db = noko_work::workstore::open_read_only(&store)
        .unwrap()
        .unwrap();
    let before: (String, i64, String) = db.connection().query_row(
        "SELECT t.state, (SELECT count(*) FROM work_attempts WHERE task_id=t.id), h.status FROM work_tasks t JOIN work_handovers h ON h.task_id=t.id WHERE t.id='task-1'",
        [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    ).unwrap();
    assert_eq!(before.0, "waiting");
    assert_eq!(before.2, "sealed");
    let released: (String, String) = db.connection().query_row(
        "SELECT a.state, l.state FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id WHERE a.task_id='task-1' AND a.launch_phase='terminal' ORDER BY a.rowid DESC LIMIT 1",
        [], |row| Ok((row.get(0)?, row.get(1)?)),
    ).unwrap();
    assert_eq!(released, ("reconciled".into(), "released".into()));
    let (good, _) = server(&store, false).await;
    let second = invoke(
        &root,
        &good.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert!(
        second.status.success(),
        "{}",
        String::from_utf8_lossy(&second.stderr)
    );
    drop(db);
    let db = noko_work::workstore::open_read_only(&store)
        .unwrap()
        .unwrap();
    let after: i64 = db
        .connection()
        .query_row(
            "SELECT count(*) FROM work_attempts WHERE task_id='task-1'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(
        after,
        before.1 + 1,
        "{}",
        String::from_utf8_lossy(&second.stderr)
    );
    let retry: (String, String, String) = db.connection().query_row(
        "SELECT t.state,a.state,l.state FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id WHERE t.id='task-1' ORDER BY a.generation DESC LIMIT 1",
        [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    ).unwrap();
    assert_eq!(
        retry,
        ("succeeded".into(), "reconciled".into(), "released".into())
    );
}

async fn check_snapshot_failure(retry: bool) {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let (bad, _) = server_with_snapshot(&store, true, true).await;
    let first = invoke(
        &root,
        &bad.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    let first_error = String::from_utf8_lossy(&first.stderr);
    assert!(!first.status.success(), "{first:?}");
    assert!(
        first_error.contains("invalid handover response"),
        "{first_error}"
    );
    assert!(
        !first_error.contains("failed to release attempt"),
        "{first_error}"
    );
    let db = noko_work::workstore::open_read_only(&store)
        .unwrap()
        .unwrap();
    let state: (String, String) = db.connection().query_row(
        "SELECT a.state,l.state FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id WHERE a.task_id='task-1' ORDER BY a.generation DESC LIMIT 1",
        [], |row| Ok((row.get(0)?, row.get(1)?)),
    ).unwrap();
    assert_eq!(state, ("terminal".into(), "fenced".into()));
    drop(db);
    if retry {
        let (good, _) = server(&store, false).await;
        let result = invoke(
            &root,
            &good.uri(),
            &["task", "takeover", "task-1", "--handover-id", &id],
        );
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn snapshot_failure_fences_attempt() {
    check_snapshot_failure(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "noko-work must allow retry after a snapshot-backed failed takeover"]
async fn snapshot_failure_retry_completes() {
    check_snapshot_failure(true).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn takeover_after_a_handover_calls_the_workflow() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    work_task_support::caller(
        root.root(),
        serde_json::json!({"id": "first", "kind": "plugin", "pluginId": "noko/handover-request",
            "version": "1", "config": {"reason": "userPresenceRequired",
                "presence": {"traits": ["interactive"], "instructions": "Attend"},
                "resumeStepId": "call"}}),
    );
    let id = run_handover(&root);
    let (endpoint, _) = server(&store, false).await;
    let taken = invoke(
        &root,
        &endpoint.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert!(taken.status.success(), "{taken:?}");
    let children: i64 = noko_store_sqlite::schema::open(&store)
        .unwrap()
        .connection()
        .query_row(
            "SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE parent_session_id IS NOT NULL",
            [],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(children, 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_handover_inside_a_callee_suspends_the_root_after_the_call() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    work_task_support::caller(root.root(), work_task_support::compose("first", "first"));
    std::fs::write(
        root.root()
            .join(work_task_support::CALLEE)
            .join("workflow.json"),
        serde_json::json!({"id": "callee",
            "nodes": [
                {"id": "ask", "kind": "plugin", "pluginId": "noko/handover-request",
                    "version": "1", "config": {"reason": "userPresenceRequired",
                        "presence": {"traits": ["interactive"], "instructions": "Attend"},
                        "resumeStepId": "work"}},
                work_task_support::compose("work", "callee")],
            "steps": [
                {"id": "ask", "nodeId": "ask", "transitions": [{"toStepId": "work"}]},
                {"id": "work", "nodeId": "work"}]})
        .to_string(),
    )
    .unwrap();
    // The call enters the callee at `work`, so point it at the asking step.
    let definition = root.root().join("fixture/workflow.json");
    let text = std::fs::read_to_string(&definition).unwrap();
    std::fs::write(
        &definition,
        text.replace(r#""toStepId":"work""#, r#""toStepId":"ask""#),
    )
    .unwrap();
    let id = run_handover(&root);
    let database = noko_store_sqlite::schema::open(&store).unwrap();
    let (resume, children): (String, i64) = database
        .connection()
        .query_row(
            "SELECT json_extract(payload_json,'$.authoredEnvelope.resumeStepId'), (SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE parent_session_id IS NOT NULL) FROM work_handover_requests",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!((resume.as_str(), children), ("after", 1));
    drop(database);
    let (endpoint, _) = server(&store, false).await;
    let taken = invoke(
        &root,
        &endpoint.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert!(taken.status.success(), "{taken:?}");
}

/// The remote form refuses a broken grand-callee before it asks for a takeover.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn takeover_refuses_a_broken_grand_callee_before_any_request() {
    use work_task_support::{Grand, admission_rows, deep_caller, write_grand};
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    deep_caller(root.root(), Grand::Sound);
    let fixture = root
        .root()
        .canonicalize()
        .unwrap()
        .join("fixture/workflow.json");
    let mut workflow: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&fixture).unwrap()).unwrap();
    workflow["nodes"][0] = serde_json::json!({"id": "first", "kind": "plugin",
        "pluginId": "noko/handover-request", "version": "1",
        "config": {"reason": "userPresenceRequired",
            "presence": {"traits": ["interactive"], "instructions": "Attend"},
            "resumeStepId": "call"}});
    std::fs::write(&fixture, workflow.to_string()).unwrap();
    let id = run_handover(&root);
    write_grand(root.root(), Grand::Untimed);
    root.register_workflow_path(&root.root().join(work_task_support::GRAND));
    let before = admission_rows(&store);
    let (endpoint, seen) = server(&store, false).await;
    let taken = invoke(
        &root,
        &endpoint.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert!(!taken.status.success(), "{taken:?}");
    let stderr = String::from_utf8_lossy(&taken.stderr);
    assert!(
        stderr.contains("step timeout requires a verified cancellation contract"),
        "{stderr}"
    );
    assert_eq!(admission_rows(&store), before, "{stderr}");
    let requests = format!("{:?}", seen.lock().unwrap());
    assert!(!requests.contains("takeoverTask"), "{requests}");
}
