#![cfg(unix)]
mod work_task_support;

use async_graphql::{EmptySubscription, Request, Schema, Variables};
use noko_graphql::{
    handover::{
        HandoverMutation, HandoverPlacement, HandoverPrincipalPolicy, HandoverQuery,
        HostTaskHandoverProvider, RuntimeHandoverHost,
    },
    registry::RegistryPrincipal,
};
use std::{
    num::NonZeroUsize,
    path::Path,
    process::{Command, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use wiremock::{
    Mock, MockServer, Request as WireRequest, Respond, ResponseTemplate, matchers::method,
};
use work_task_support::{run_handover, seed_store, task};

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
fn invoke(root: &Path, store: &Path, endpoint: &str, args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_noko"))
        .current_dir(root)
        .env("HOME", root.canonicalize().unwrap())
        .env("SYNTH", TOKEN)
        .args(args)
        .args([
            "--session-store",
            store.to_str().unwrap(),
            "--endpoint",
            endpoint,
            "--auth-token-env",
            "SYNTH",
        ])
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 1);
    let id = run_handover(root.path(), &store);
    let (server, seen) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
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
    let show = task(
        root.path(),
        &[
            "task",
            "show",
            "task-1",
            "--session-store",
            store.to_str().unwrap(),
        ],
    );
    assert!(
        serde_json::from_slice::<serde_json::Value>(&show.stdout).unwrap()["state"] == "succeeded",
        "{show:?}"
    );
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_suspended_exit_5() {
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 2);
    let id = run_handover(root.path(), &store);
    let (server, _) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 1);
    let id = run_handover(root.path(), &store);
    let (server, seen) = server(&store).await;
    let packet = root.path().canonicalize().unwrap().join("packet.json");
    std::fs::write(
        &packet,
        serde_json::json!({"handoverId":id,"digest":"wrong"}).to_string(),
    )
    .unwrap();
    let output = invoke(
        root.path(),
        &store,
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 0);
    let (server, seen) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
        &server.uri(),
        &["task", "takeover", "missing"],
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
async fn task_takeover_build_failure_does_not_reserve_attempt() {
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 1);
    let id = run_handover(root.path(), &store);
    let before = store_state(&store);
    std::fs::write(root.path().join("fixture/workflow.json"), "invalid").unwrap();
    let (server, seen) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
        &server.uri(),
        &["task", "takeover", "task-1", "--handover-id", &id],
    );
    assert_eq!(output.status.code(), Some(1));
    assert_no_takeover(&seen);
    assert_eq!(store_state(&store), before);
}
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn task_takeover_principal_mismatch_unauthorized() {
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 1);
    let id = run_handover(root.path(), &store);
    let before = store_state(&store);
    let (server, _) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 1);
    run_handover(root.path(), &store);
    let (server, _) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 0);
    let (server, _) = server(&store).await;
    let output = invoke(
        root.path(),
        &store,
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
    let root = tempfile::tempdir().unwrap();
    let store = seed_store(root.path(), true, 0);
    let (server, seen) = server(&store).await;
    let mut child = Command::new(env!("CARGO_BIN_EXE_noko"))
        .current_dir(root.path())
        .env("HOME", root.path().canonicalize().unwrap())
        .env("SYNTH", TOKEN)
        .args([
            "task",
            "serve",
            "--takeover",
            "--poll-interval-ms",
            "50",
            "--session-store",
            store.to_str().unwrap(),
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
    assert!(!seen.lock().unwrap().is_empty());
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
