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
    process::{Command, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use wiremock::{
    Mock, MockServer, Request as WireRequest, Respond, ResponseTemplate, matchers::method,
};
use work_task_support::seed_store;

const TOKEN: &str = "synthetic-test-bearer-value";
type TestSchema = Schema<HandoverQuery, HandoverMutation, EmptySubscription>;
type SeenRequests = Arc<Mutex<Vec<(String, String)>>>;

struct GraphqlResponder {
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
        ResponseTemplate::new(200).set_body_json(serde_json::to_value(response).unwrap())
    }
}

async fn server(store: &Path) -> (MockServer, SeenRequests) {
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

fn store_state(store: &Path) -> Vec<String> {
    let db = noko_work::workstore::open_read_only(store)
        .unwrap()
        .unwrap();
    ["work_tasks", "work_attempts", "work_leases", "work_handovers", "work_evidence"]
        .iter()
        .map(|table| {
            let sql = format!("SELECT COALESCE(json_group_array(json_object('rowid', rowid, 'payload', quote(payload_json))), '[]') FROM {table}");
            // Leases have no payload column, so capture their complete fields separately.
            let sql = if *table == "work_leases" {
                "SELECT COALESCE(json_group_array(json_array(session_id,fence,state,credential_digest,expires_at)), '[]') FROM work_leases".to_owned()
            } else { sql };
            db.connection().query_row(&sql, [], |row| row.get(0)).unwrap()
        }).collect()
}

fn assert_no_takeover(seen: &SeenRequests) {
    assert!(
        !seen
            .lock()
            .unwrap()
            .iter()
            .any(|(_, query)| query.contains("takeoverTask"))
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_endpoint_token_from_env_and_not_disclosed() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let (server, seen) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
    assert!(
        seen.lock()
            .unwrap()
            .iter()
            .any(|(auth, _)| auth == &format!("Bearer {TOKEN}"))
    );
    assert!(!String::from_utf8_lossy(&output.stdout).contains(TOKEN));
    assert!(!String::from_utf8_lossy(&output.stderr).contains(TOKEN));
    let show = root
        .command()
        .args(["task", "show", "task-1"])
        .output()
        .unwrap();
    assert!(
        serde_json::from_slice::<serde_json::Value>(&show.stdout).unwrap()["state"] == "succeeded",
        "{show:?}"
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_suspended_exit_5() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 2);
    let id = run_handover(&root);
    let (server, _) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    let result: serde_json::Value = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|value| value["taskId"] == "task-1" && value["handoverId"].is_string())
        .unwrap();
    let successor = result["handoverId"].as_str().unwrap();
    assert_ne!(successor, id);
    assert_eq!(
        output.status.code(),
        Some(5),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_packet_digest_mismatch_fails_before_mutation() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let (server, seen) = server(&store).await;
    let packet = root.root().canonicalize().unwrap().join("packet.json");
    std::fs::write(
        &packet,
        serde_json::json!({"handoverId":id,"digest":"wrong"}).to_string(),
    )
    .unwrap();
    let output = invoke(
        &root,
        &server.uri(),
        &[
            "task",
            "takeover",
            "task-1",
            "--packet",
            packet.to_str().unwrap(),
        ],
    );
    assert_eq!(
        output.status.code(),
        Some(1),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
    assert_no_takeover(&seen);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_requires_shared_store() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    let (server, seen) = server(&store).await;
    let output = invoke(&root, &server.uri(), &["task", "takeover", "missing"]);
    assert_eq!(
        output.status.code(),
        Some(1),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
    assert_no_takeover(&seen);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_build_failure_does_not_reserve_attempt() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let before = store_state(&store);
    // Corrupt the stored workflow to exercise admission failure; registration rejects invalid definitions.
    let db = noko_store_sqlite::schema::open(&store).unwrap();
    let definition: String = db
        .connection()
        .query_row(
            "SELECT definition_json FROM workflows WHERE id='fixture'",
            [],
            |row| row.get(0),
        )
        .unwrap();
    let mut definition: serde_json::Value = serde_json::from_str(&definition).unwrap();
    definition["steps"][0]["nodeId"] = serde_json::json!("missing");
    let definition = serde_json::to_string(&definition).unwrap();
    db.connection()
        .execute(
            "UPDATE workflows SET definition_json=?1 WHERE id='fixture'",
            [&definition],
        )
        .unwrap();
    drop(db);
    let (server, seen) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert_eq!(output.status.code(), Some(1));
    assert_no_takeover(&seen);
    assert_eq!(store_state(&store), before);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_principal_mismatch_unauthorized() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    let id = run_handover(&root);
    let before = store_state(&store);
    let (server, _) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &[
            "task",
            "takeover",
            "task-1",
            "--handover-id",
            &id,
            "--principal",
            "other",
        ],
    );
    assert_eq!(
        output.status.code(),
        Some(1),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .to_lowercase()
            .contains("unauthorized")
    );
    assert_eq!(store_state(&store), before);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_serve_once_takes_over_awaiting_handover() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 1);
    run_handover(&root);
    let (server, _) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &["task", "serve", "--takeover", "--once"],
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
    let result: serde_json::Value = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|value| value["taskId"] == "task-1")
        .unwrap();
    assert_eq!(result["taskId"], "task-1");
    assert_eq!(result["status"], 0);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_serve_once_idle_exits_success() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    let (server, _) = server(&store).await;
    let output = invoke(
        &root,
        &server.uri(),
        &["task", "serve", "--takeover", "--once"],
    );
    assert_eq!(
        output.status.code(),
        Some(0),
        "status: {:?}, stderr: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr).replace(TOKEN, "[redacted]")
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_serve_cancellation_exits_success() {
    let root = IsolatedNokoEnv::new();
    let store = seeded(&root, 0);
    let (server, seen) = server(&store).await;
    let mut child = root
        .command()
        .env("SYNTH", TOKEN)
        .args([
            "task",
            "serve",
            "--takeover",
            "--poll-interval-ms",
            "50",
            "--endpoint",
            &server.uri(),
            "--auth-token-env",
            "SYNTH",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let start = Instant::now();
    while seen.lock().unwrap().is_empty() && start.elapsed() < Duration::from_secs(10) {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    if seen.lock().unwrap().is_empty() {
        let _ = child.kill();
        let output = child.wait_with_output().unwrap();
        panic!(
            "serve did not poll: status={:?}, stderr={}",
            output.status,
            String::from_utf8_lossy(&output.stderr)
        );
    }
    assert!(
        Command::new("kill")
            .args(["-INT", &child.id().to_string()])
            .status()
            .unwrap()
            .success()
    );
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            assert_eq!(status.code(), Some(0));
            break;
        }
        if start.elapsed() > Duration::from_secs(10) {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("serve did not exit after SIGINT");
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}
