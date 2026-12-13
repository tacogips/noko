#![cfg(unix)]

use async_graphql::{EmptySubscription, Request, Schema, Variables};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::{handover::*, registry::RegistryPrincipal};
use noko_session::{
    model::{SessionId, SessionSnapshot, SessionStatus},
    store::{RuntimeTx, SessionStore},
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::SqliteStore;
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    handover::model::{HandoverContract, HandoverPacket as DurablePacket},
    ids::{AttemptId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::{lease, report, schema},
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::{
    num::NonZeroUsize,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};

const SOURCE_TOKEN: &[u8] = b"synthetic-original-credential-32bytes";
pub(crate) fn now() -> InstantUtc {
    "2026-12-01T04:00:00Z".parse().unwrap()
}
pub(crate) fn actor() -> RegistryPrincipal {
    RegistryPrincipal {
        id: "actor".into(),
        locally_trusted: false,
        authoring: false,
    }
}
#[derive(Default)]
struct Host {
    report_calls: AtomicUsize,
    deny_report: AtomicBool,
    binding: Mutex<Option<HandoverRuntimeBinding>>,
}
impl HandoverHost for Host {
    fn authorize(&self, _: &RegistryPrincipal, _: Option<&str>) -> Result<(), HandoverErrorCode> {
        Ok(())
    }
    fn placement(&self, _: &RegistryPrincipal) -> Result<HandoverPlacement, HandoverErrorCode> {
        Ok(HandoverPlacement {
            host_id: "host".into(),
            traits: vec!["screen".into()],
            backend: None,
            model: None,
        })
    }
    fn confirm_cancellation(
        &self,
        _: &RegistryPrincipal,
        _: &HandoverRuntimeBinding,
    ) -> Result<(), HandoverErrorCode> {
        Err(HandoverErrorCode::Conflict)
    }
    fn verify_report(
        &self,
        _: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        _: &SessionSnapshot,
    ) -> Result<(), HandoverErrorCode> {
        *self.binding.lock().unwrap() = Some(binding.clone());
        self.report_calls.fetch_add(1, Ordering::SeqCst);
        if self.deny_report.load(Ordering::SeqCst) {
            return Err(HandoverErrorCode::Unauthorized);
        }
        Ok(())
    }
    fn continuation(
        &self,
        _: &RegistryPrincipal,
        _: &HandoverRuntimeBinding,
        _: &SessionSnapshot,
    ) -> Result<Option<DurablePacket>, HandoverErrorCode> {
        Ok(None)
    }
}
fn snapshot(session: &str, status: SessionStatus) -> SessionSnapshot {
    let id = SessionId::new(session).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status,
        failure_kind: None,
        current_step_id: None,
        created_at: now(),
        updated_at: now(),
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}
pub(crate) fn fixture(root: &Path) -> SqliteStore {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(root).unwrap());
    store.immediate_transaction(|tx| {
    let conn = tx.connection();
    schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
    conn
        .execute("INSERT INTO work_intents VALUES('intent','{}')", [])
        .unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "test".into(),
        "test".into(),
    );
    task.state = TaskState::Running;
    task.fence = 5;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    conn
        .execute(
            "INSERT INTO work_tasks VALUES('task','intent',1,5,'running',?1)",
            params![serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
    let attempt = Attempt {
        id: AttemptId::new("source-attempt").unwrap(),
        task_id: task.id,
        generation: 4,
        session_id: "source-session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Prepared,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::Authorized,
            token_digest: String::new(),
            reserved_at: now(),
            authorized_at: Some(now()),
            node_started_at: None,
            updated_at: now(),
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('source-session','source-attempt','task','prepared',4,'authorized',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
    conn
        .execute(
            "INSERT INTO work_leases VALUES('source-session',5,'active',?1,'2026-12-01T04:10:00Z')",
            params![lease::credential_digest(SOURCE_TOKEN)],
        )
        .unwrap();
    let mut packet = DurablePacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: serde_json::from_value(json!({"resumeStepId":"next"})).unwrap(),
    });
    packet.properties = serde_json::from_value(json!({"id":"handover","taskId":"task","intentId":"intent","fromAttemptId":"source-attempt","fromSessionId":"source-session","generation":4,"createdAt":"2026-12-01T04:00:00.000Z","reason":{"kind":"userPresenceRequired","presence":{"traits":["screen"]}},"workflow":{"workflowId":"workflow"}})).unwrap();
    let packet = packet.sealed().unwrap();
    tx.save_snapshot_tx(&snapshot("source-session", SessionStatus::Running))?;
    let suspended = snapshot("source-session", SessionStatus::Suspended);
    let report = report::ReportInput {
        attempt_id: &attempt.id,
        fence: 5,
        lease_credential: SOURCE_TOKEN,
        snapshot: &suspended,
        deliverables: &[],
        handover: Some(&packet),
        now: now(),
    };
    report::stage_suspension(tx, &report).unwrap();
    report::reconcile(tx, report).unwrap();
    Ok(())
    }).unwrap();
    store
}

pub(crate) fn test_root() -> PathBuf {
    let root = std::env::temp_dir().join(format!("noko-handover-test-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    root.canonicalize().unwrap()
}

fn mount(
    root: &Path,
    store: Arc<SqliteStore>,
) -> (
    Schema<HandoverQuery, HandoverMutation, EmptySubscription>,
    Arc<Host>,
) {
    let host = Arc::new(Host::default());
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.to_owned(),
        store,
        host.clone(),
        Arc::new(FakeClock::new(now())),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    (schema, host)
}

#[tokio::test]
async fn graphql_durable_handover_replays_and_rejects_mismatches() {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    let (schema, host) = mount(&root, store.clone());
    let read = schema.execute(Request::new("{ taskHandover(taskId: \"task\") { handover { handoverId digest } errors { code } } }").data(actor())).await;
    assert!(read.errors.is_empty(), "{:?}", read.errors);
    assert_eq!(
        read.data.into_json().unwrap()["taskHandover"]["handover"]["handoverId"],
        "handover"
    );
    let query = "mutation { takeoverTask(input: { taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"] }) { attemptId sessionId heartbeatToken errors { code } } }";
    let response = schema.execute(Request::new(query).data(actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let data = response.data.into_json().unwrap();
    let result = &data["takeoverTask"];
    assert_eq!(result["errors"], json!([]));
    let attempt = result["attemptId"].as_str().unwrap();
    let session = result["sessionId"].as_str().unwrap();
    let token = result["heartbeatToken"].as_str().unwrap();
    let heartbeat = "mutation($id:String!, $token:String!) { heartbeatAttempt(attemptId:$id, token:$token) { fenced errors { code } } }";
    let invoke = |token: &str| {
        Request::new(heartbeat)
            .variables(Variables::from_json(json!({"id":attempt,"token":token})))
            .data(actor())
    };
    let response = schema.execute(invoke(token)).await;
    assert_eq!(
        response.data.into_json().unwrap()["heartbeatAttempt"]["errors"],
        json!([])
    );
    let response = schema.execute(invoke("bad")).await;
    assert_eq!(
        response.data.into_json().unwrap()["heartbeatAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    let report_query = "mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState decisionKind errors { code } } }";
    let snapshot = serde_json::to_value(snapshot(session, SessionStatus::Completed)).unwrap();
    let invoke_report = |snapshot: Value| {
        Request::new(report_query).variables(Variables::from_json(json!({"input":{"attemptId":attempt,"token":token,"snapshot":snapshot,"deliverables":[]}}))).data(actor())
    };
    let before = takeover_state(&store);
    let evidence_before = evidence_count(&store);
    host.deny_report.store(true, Ordering::SeqCst);
    let denied = schema.execute(invoke_report(snapshot.clone())).await;
    assert_eq!(
        denied.data.into_json().unwrap()["reportAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(takeover_state(&store), before);
    assert_eq!(evidence_count(&store), evidence_before);
    host.deny_report.store(false, Ordering::SeqCst);
    host.report_calls.store(0, Ordering::SeqCst);
    let first = schema.execute(invoke_report(snapshot.clone())).await;
    assert!(first.errors.is_empty(), "{:?}", first.errors);
    let first = first.data.into_json().unwrap()["reportAttempt"].clone();
    assert_eq!(first["errors"], json!([]));
    assert_eq!(host.report_calls.load(Ordering::SeqCst), 1);
    let binding = host.binding.lock().unwrap().clone().unwrap();
    assert_eq!(binding.task_id, "task");
    assert_eq!(binding.attempt_id, attempt);
    assert_eq!(binding.session_id, session);
    assert_eq!(binding.host_id, "host");
    assert_eq!(binding.fence, 7);
    let replay = schema.execute(invoke_report(snapshot.clone())).await;
    assert_eq!(replay.data.into_json().unwrap()["reportAttempt"], first);
    assert_eq!(host.report_calls.load(Ordering::SeqCst), 1);
    let wrong_token = URL_SAFE_NO_PAD.encode([42u8; 32]);
    let denied = schema.execute(Request::new(report_query).variables(Variables::from_json(
        json!({"input":{"attemptId":attempt,"token":wrong_token,"snapshot":snapshot,"deliverables":[]}})
    )).data(actor())).await;
    assert_eq!(
        denied.data.into_json().unwrap()["reportAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(host.report_calls.load(Ordering::SeqCst), 1);
    let mut mismatch = snapshot;
    mismatch["metadata"] = json!({"changed":true});
    let changed = schema.execute(invoke_report(mismatch)).await;
    assert_eq!(
        changed.data.into_json().unwrap()["reportAttempt"]["errors"][0]["code"],
        "conflict"
    );
    assert_eq!(host.report_calls.load(Ordering::SeqCst), 1);
    std::fs::remove_dir_all(root).unwrap();
}

#[derive(Debug, PartialEq, Eq)]
struct TakeoverState {
    task: (String, i64, i64),
    lease: (String, i64, Option<String>, String),
    packet: (String, String),
    attempts: i64,
    leases: i64,
}

fn evidence_count(store: &SqliteStore) -> i64 {
    store
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM work_evidence", [], |r| r.get(0))
                .unwrap())
        })
        .unwrap()
}

fn takeover_state(store: &SqliteStore) -> TakeoverState {
    store
        .transaction(|tx| {
            let conn = tx.connection();
            Ok(TakeoverState {
                task: conn.query_row(
                    "SELECT state,version,fence FROM work_tasks WHERE id='task'",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                ).unwrap(),
                lease: conn.query_row(
                    "SELECT state,fence,credential_digest,expires_at FROM work_leases WHERE session_id='source-session'",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                ).unwrap(),
                packet: conn.query_row(
                    "SELECT status,digest FROM work_handovers WHERE id='handover'",
                    [],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                ).unwrap(),
                attempts: conn.query_row("SELECT count(*) FROM work_attempts", [], |r| r.get(0)).unwrap(),
                leases: conn.query_row("SELECT count(*) FROM work_leases", [], |r| r.get(0)).unwrap(),
            })
        })
        .unwrap()
}

#[tokio::test]
async fn timeout_admission_rejects_before_takeover_reservation() {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    store
        .immediate_transaction(|tx| {
            let conn = tx.connection();
            conn.execute(
                "INSERT INTO workflow_execution_owners VALUES('source-session','actor','workflow')",
                [],
            )
            .unwrap();
            let admission = serde_json::to_vec(&json!({"version":2,"defaultTimeoutMs":1})).unwrap();
            conn.execute(
                "INSERT INTO workflow_execution_admissions VALUES('source-session',1,?1)",
                params![admission],
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
    let before = takeover_state(&store);
    let (schema, _) = mount(&root, store.clone());
    let response = schema.execute(Request::new(
        "mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId heartbeatToken errors { code } } }"
    ).data(actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let result = response.data.into_json().unwrap();
    assert_eq!(result["takeoverTask"]["errors"][0]["code"], "conflict");
    assert!(result["takeoverTask"]["attemptId"].is_null());
    assert!(result["takeoverTask"]["heartbeatToken"].is_null());
    assert_eq!(takeover_state(&store), before);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

fn sealed_source_packet(store: &SqliteStore) -> DurablePacket {
    store
        .transaction(|tx| {
            let (payload, digest): (String, String) = tx.connection().query_row(
                "SELECT payload_json,digest FROM work_handovers
                 WHERE id='handover' AND task_id='task' AND session_id='source-session' AND status='sealed'",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            ).unwrap();
            let packet: DurablePacket = serde_json::from_str(&payload).unwrap();
            assert_eq!(packet.canonical_digest().unwrap(), digest);
            assert_eq!(packet.digest, digest);
            Ok(packet)
        })
        .unwrap()
}

#[tokio::test]
async fn sealed_checkpoint_failure_is_a_conflict_without_lease_or_packet_disclosure() {
    let root = test_root();
    let deliverable = json!({"kind":"repository","repository":{
        "root":"/fixture/private-checkpoint","remote":"origin","branch":"fixture/branch",
        "baseRevision":"base","headCommit":"head","dirtyPaths":[],
        "state":{"kind":"checkpointFailed","reason":"fixture private checkpoint reason"}
    }});
    let store = Arc::new(fixture(&root));
    // A historical producer could persist a digest-valid packet that fails today's
    // checkpoint policy. Seed that exact sealed row after a valid staged report.
    let mut legacy_packet = sealed_source_packet(&store);
    legacy_packet
        .properties
        .insert("deliverables".into(), json!([deliverable]));
    let legacy_packet = legacy_packet.sealed().unwrap();
    store.immediate_transaction(|tx| {
        let changed = tx.connection().execute(
            "UPDATE work_handovers SET payload_json=?1,digest=?2
             WHERE id='handover' AND task_id='task' AND session_id='source-session' AND status='sealed'",
            params![serde_json::to_string(&legacy_packet).unwrap(), legacy_packet.digest.clone()],
        ).unwrap();
        assert_eq!(changed, 1);
        Ok(())
    }).unwrap();
    assert_eq!(sealed_source_packet(&store), legacy_packet);
    let before = takeover_state(&store);
    assert_eq!(before.task, ("waiting".into(), 2, 6));
    assert_eq!(before.packet.0, "sealed");
    assert_eq!(before.attempts, 1);
    assert_eq!(before.leases, 1);
    let (schema, _host) = mount(&root, store);
    let request = Request::new(r#"
        mutation {
          takeoverTask(input: {taskId: "task", handoverId: "handover", hostId: "host", traits: ["screen"]}) {
            attemptId sessionId heartbeatToken heartbeatMs fence expiresAt packet { digest } answer { questionId }
            errors { code message }
          }
        }
    "#).data(actor());
    let response = schema.execute(request).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap(),
        json!({"takeoverTask":{
            "attemptId":null, "sessionId":null, "heartbeatToken":null, "heartbeatMs":null,
            "fence":null, "expiresAt":null, "packet":null, "answer":null,
            "errors":[{"code":"conflict","message":"handover state conflicts with the request"}]
        }})
    );
    drop(schema);
    let reopened = SqliteStore::from_database(noko_store_sqlite::schema::open(&root).unwrap());
    assert_eq!(takeover_state(&reopened), before);
    assert_eq!(sealed_source_packet(&reopened), legacy_packet);
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn immediate_request_persists_when_delivery_is_unavailable() {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    let (schema, _host) = mount(&root, store.clone());
    let takeover = schema.execute(Request::new("mutation { takeoverTask(input: { taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"] }) { attemptId sessionId errors { code } } }").data(actor())).await;
    assert!(takeover.errors.is_empty(), "{:?}", takeover.errors);
    let data = takeover.data.into_json().unwrap();
    assert_eq!(data["takeoverTask"]["errors"], json!([]));
    let session_id = data["takeoverTask"]["sessionId"].as_str().unwrap();
    store
        .immediate_transaction(|tx| {
            noko_work::workstore::launch::mark_node_started(tx, session_id, now()).unwrap();
            Ok(())
        })
        .unwrap();
    let request = || {
        Request::new("mutation { requestTaskHandover(input: { taskId: \"task\", reason: \"handover\", immediate: true }) { requestId errors { code } } }").data(actor())
    };
    let denied = schema.execute(request()).await;
    assert_eq!(
        denied.data.into_json().unwrap()["requestTaskHandover"]["errors"][0]["code"],
        "conflict"
    );
    let counts = || {
        store.transaction(|tx| Ok(tx.connection().query_row("SELECT (SELECT count(*) FROM work_handover_requests),(SELECT count(*) FROM work_cancellations)", [], |r| Ok((r.get::<_, i64>(0)?,r.get::<_, i64>(1)?))).unwrap())).unwrap()
    };
    assert_eq!(counts(), (1, 1));
    let replay =
        schema.execute(request()).await.data.into_json().unwrap()["requestTaskHandover"].clone();
    assert_eq!(replay["errors"][0]["code"], "conflict");
    assert_eq!(counts(), (1, 1));
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

pub(crate) fn mount_runtime_authority(
    root: &Path,
    store: Arc<SqliteStore>,
) -> (
    Schema<HandoverQuery, HandoverMutation, EmptySubscription>,
    Arc<RuntimeHandoverHost>,
) {
    let policy = HandoverPrincipalPolicy {
        principal_id: "actor".into(),
        tasks: ["task".to_owned()].into_iter().collect(),
        placement: HandoverPlacement {
            host_id: "host".into(),
            traits: vec!["screen".into()],
            backend: None,
            model: None,
        },
    };
    let host = Arc::new(
        RuntimeHandoverHost::new(
            vec![policy],
            NonZeroUsize::new(1).unwrap(),
            NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.to_owned(),
        store,
        host.clone(),
        Arc::new(FakeClock::new(now())),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    (schema, host)
}

#[tokio::test]
async fn runtime_authority_binds_real_sqlite_report_to_published_evidence() {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    let (schema, host) = mount_runtime_authority(&root, Arc::clone(&store));
    let takeover = schema.execute(Request::new("mutation { takeoverTask(input: { taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"] }) { attemptId sessionId fence heartbeatToken errors { code } } }").data(actor())).await.data.into_json().unwrap();
    let result = &takeover["takeoverTask"];
    assert_eq!(result["errors"], json!([]));
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: result["attemptId"].as_str().unwrap().into(),
        session_id: result["sessionId"].as_str().unwrap().into(),
        fence: result["fence"].as_u64().unwrap(),
        host_id: "host".into(),
    };
    let capability = host.register(binding.clone()).unwrap();
    assert_eq!(
        host.confirm_cancellation(&actor(), &binding),
        Err(HandoverErrorCode::Conflict)
    );
    let mut foreign = binding.clone();
    foreign.fence += 1;
    assert_eq!(
        host.confirm_cancellation(&actor(), &foreign),
        Err(HandoverErrorCode::Unauthorized)
    );
    let terminal = snapshot(&binding.session_id, SessionStatus::Completed);
    let report_query = "mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState errors { code } } }";
    let request = |value: Value| {
        Request::new(report_query).variables(Variables::from_json(json!({"input":{"attemptId":binding.attempt_id,"token":result["heartbeatToken"],"snapshot":value,"deliverables":[]}}))).data(actor())
    };
    let value = serde_json::to_value(&terminal).unwrap();
    let before = takeover_state(&store);
    let response = schema
        .execute(request(value.clone()))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(
        response["reportAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(takeover_state(&store), before);
    let response = schema
        .execute(request(json!({"bad":true})))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(
        response["reportAttempt"]["errors"][0]["code"],
        "invalid_input"
    );
    assert_eq!(
        capability.publish_terminal(snapshot("foreign", SessionStatus::Completed), None),
        Err(HandoverErrorCode::Unauthorized)
    );
    capability.publish_terminal(terminal.clone(), None).unwrap();
    assert_eq!(
        capability.publish_terminal(terminal, None),
        Err(HandoverErrorCode::Conflict)
    );
    let mut changed = value.clone();
    changed["metadata"] = json!({"foreign":true});
    let response = schema
        .execute(request(changed))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(
        response["reportAttempt"]["errors"][0]["code"],
        "unauthorized"
    );
    assert_eq!(takeover_state(&store), before);
    let first = schema
        .execute(request(value.clone()))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(first["reportAttempt"]["errors"], json!([]));
    host.retire(&binding).unwrap();
    assert_eq!(
        host.verify_report(
            &actor(),
            &binding,
            &snapshot(&binding.session_id, SessionStatus::Completed)
        ),
        Err(HandoverErrorCode::Unauthorized)
    );
    assert_eq!(
        schema
            .execute(request(value))
            .await
            .data
            .into_json()
            .unwrap(),
        first
    );
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[derive(Debug, PartialEq)]
struct SuccessorState {
    attempt: String,
    lease: String,
    snapshot: SessionSnapshot,
}

fn successor_state(
    store: &SqliteStore,
    attempt_id: &str,
    session_id: &SessionId,
) -> SuccessorState {
    store
        .transaction(|tx| {
            let conn = tx.connection();
            let attempt = conn.query_row(
                "SELECT json_array(session_id, attempt_id, task_id, state, generation, launch_phase,
                    launch_token_digest, authorized_at, node_started_at, payload_json, superseded_by_fence)
                 FROM work_attempts WHERE attempt_id=?1 AND session_id=?2",
                params![attempt_id, session_id.as_str()],
                |row| row.get(0),
            ).unwrap();
            let lease = conn.query_row(
                "SELECT json_array(session_id, fence, state, credential_digest, expires_at)
                 FROM work_leases WHERE session_id=?1",
                params![session_id.as_str()],
                |row| row.get(0),
            ).unwrap();
            Ok(SuccessorState {
                attempt,
                lease,
                snapshot: tx.load_snapshot_tx(session_id)?,
            })
        })
        .unwrap()
}

async fn assert_fresh_report_rejects_mismatched_evidence(
    change_binding: impl FnOnce(&mut HandoverRuntimeBinding),
) {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    let (schema, host) = mount_runtime_authority(&root, Arc::clone(&store));
    let takeover = schema.execute(Request::new(r#"
        mutation { takeoverTask(input: { taskId: "task", handoverId: "handover", hostId: "host", traits: ["screen"] }) {
            attemptId sessionId fence heartbeatToken errors { code }
        } }
    "#).data(actor())).await;
    assert!(takeover.errors.is_empty(), "{:?}", takeover.errors);
    let data = takeover.data.into_json().unwrap();
    let takeover = &data["takeoverTask"];
    assert_eq!(takeover["errors"], json!([]));
    let attempt_id = takeover["attemptId"].as_str().unwrap();
    let session_id = takeover["sessionId"].as_str().unwrap();
    let mut published_binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: attempt_id.into(),
        session_id: session_id.into(),
        fence: takeover["fence"].as_u64().unwrap(),
        host_id: "host".into(),
    };
    change_binding(&mut published_binding);
    let mut running = snapshot(session_id, SessionStatus::Running);
    running.metadata = json!({"fixture": "persisted before denied report"});
    store.save(&running).unwrap();
    let terminal = snapshot(session_id, SessionStatus::Completed);
    host.register(published_binding.clone())
        .unwrap()
        .publish_terminal(terminal.clone(), None)
        .unwrap();
    assert_eq!(
        host.verify_report(&actor(), &published_binding, &terminal),
        Ok(())
    );

    let receipt_id = format!("evidence-report-receipt-{attempt_id}");
    let receipt_exists = || {
        store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row(
                        "SELECT EXISTS (SELECT 1 FROM work_evidence WHERE id=?1)",
                        params![&receipt_id],
                        |row| row.get::<_, i64>(0).map(|v| v != 0),
                    )
                    .unwrap())
            })
            .unwrap()
    };
    let before = takeover_state(&store);
    let successor_before = successor_state(&store, attempt_id, &running.session_id);
    let evidence_before = evidence_count(&store);
    assert_eq!(before.task.0, "running");
    assert_eq!(successor_before.snapshot, running);
    assert!(!receipt_exists());
    let response = schema.execute(Request::new(r#"
        mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState errors { code } } }
    "#).variables(Variables::from_json(json!({"input": {
        "attemptId": attempt_id, "token": takeover["heartbeatToken"], "snapshot": terminal, "deliverables": []
    }}))).data(actor())).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap()["reportAttempt"],
        json!({
            "taskState": null, "errors": [{"code": "unauthorized"}]
        })
    );
    assert_eq!(takeover_state(&store), before);
    assert_eq!(
        successor_state(&store, attempt_id, &running.session_id),
        successor_before
    );
    assert_eq!(evidence_count(&store), evidence_before);
    assert!(!receipt_exists());
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn fresh_sqlite_report_rejects_terminal_evidence_from_a_stale_fence() {
    assert_fresh_report_rejects_mismatched_evidence(|binding| {
        assert!(binding.fence > 1);
        binding.fence -= 1;
    })
    .await;
}

#[tokio::test]
async fn fresh_sqlite_report_rejects_terminal_evidence_from_another_attempt() {
    assert_fresh_report_rejects_mismatched_evidence(|binding| {
        assert_ne!(binding.attempt_id, "foreign-attempt");
        binding.attempt_id = "foreign-attempt".into();
    })
    .await;
}

#[tokio::test]
async fn runtime_cancellation_publication_gates_sqlite_request() {
    let root = test_root();
    let store = Arc::new(fixture(&root));
    let host = Arc::new(
        RuntimeHandoverHost::new(
            vec![HandoverPrincipalPolicy {
                principal_id: "actor".into(),
                tasks: ["task".to_owned()].into_iter().collect(),
                placement: HandoverPlacement {
                    host_id: "host".into(),
                    traits: vec!["screen".into()],
                    backend: None,
                    model: None,
                },
            }],
            NonZeroUsize::new(1).unwrap(),
            NonZeroUsize::new(1_000_000).unwrap(),
        )
        .unwrap(),
    );
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        host.clone(),
        Arc::new(FakeClock::new(now())),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    let takeover = schema.execute(Request::new("mutation { takeoverTask(input: {taskId: \"task\", handoverId: \"handover\", hostId: \"host\", traits: [\"screen\"]}) { attemptId sessionId fence errors { code } } }").data(actor())).await.data.into_json().unwrap();
    let take = &takeover["takeoverTask"];
    assert_eq!(take["errors"], json!([]));
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: take["attemptId"].as_str().unwrap().into(),
        session_id: take["sessionId"].as_str().unwrap().into(),
        host_id: "host".into(),
        fence: take["fence"].as_u64().unwrap(),
    };
    store
        .immediate_transaction(|tx| {
            noko_work::workstore::launch::mark_node_started(tx, &binding.session_id, now())
                .unwrap();
            Ok(())
        })
        .unwrap();
    let cap = host.register(binding).unwrap();
    let request = || {
        Request::new("mutation { requestTaskHandover(input: {taskId: \"task\", reason: \"handover\", immediate: true}) { requestId errors { code } } }").data(actor())
    };
    let first = schema.execute(request()).await.data.into_json().unwrap();
    assert_eq!(
        first["requestTaskHandover"]["errors"][0]["code"],
        "conflict"
    );
    let counts = || {
        store.transaction(|tx| Ok(tx.connection().query_row("SELECT (SELECT count(*) FROM work_handover_requests),(SELECT count(*) FROM work_cancellations)", [], |row| Ok((row.get::<_,i64>(0)?,row.get::<_,i64>(1)?))).unwrap())).unwrap()
    };
    assert_eq!(counts(), (1, 1));
    drop(cap);
    drop(schema);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn runtime_authority_limits_and_trusted_continuation() {
    let policy = HandoverPrincipalPolicy {
        principal_id: "actor".into(),
        tasks: ["task".to_owned(), "other-task".to_owned()]
            .into_iter()
            .collect(),
        placement: HandoverPlacement {
            host_id: "host".into(),
            traits: vec![],
            backend: None,
            model: None,
        },
    };
    let host = RuntimeHandoverHost::new(
        vec![policy],
        NonZeroUsize::new(1).unwrap(),
        NonZeroUsize::new(100_000).unwrap(),
    )
    .unwrap();
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: "attempt".into(),
        session_id: "session".into(),
        host_id: "host".into(),
        fence: 1,
    };
    let cap = host.register(binding.clone()).unwrap();
    let other = HandoverRuntimeBinding {
        task_id: "other-task".into(),
        attempt_id: "other-attempt".into(),
        session_id: "other-session".into(),
        host_id: "host".into(),
        fence: 1,
    };
    assert_eq!(host.authorize(&actor(), Some(&other.task_id)), Ok(()));
    assert!(matches!(
        host.register(other.clone()),
        Err(HandoverErrorCode::Conflict)
    ));
    assert!(matches!(
        host.register(binding.clone()),
        Err(HandoverErrorCode::Conflict)
    ));
    assert_eq!(
        host.authorize(&actor(), Some("foreign")),
        Err(HandoverErrorCode::Unauthorized)
    );
    let snap = snapshot("session", SessionStatus::Suspended);
    assert_eq!(
        cap.publish_terminal(snap.clone(), None),
        Err(HandoverErrorCode::InvalidInput)
    );
    let packet = DurablePacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: Default::default(),
    });
    cap.publish_terminal(snap.clone(), Some(packet.clone()))
        .unwrap();
    assert_eq!(
        host.continuation(&actor(), &binding, &snap).unwrap(),
        Some(packet)
    );
    host.retire(&binding).unwrap();
    assert!(host.register(other.clone()).is_ok());
    host.retire(&other).unwrap();
    assert!(matches!(
        host.register(binding.clone()),
        Err(HandoverErrorCode::Conflict)
    ));
    assert_eq!(
        host.verify_report(&actor(), &binding, &snap),
        Err(HandoverErrorCode::Unauthorized)
    );
    assert_eq!(
        cap.publish_terminal(snapshot("session", SessionStatus::Completed), None),
        Err(HandoverErrorCode::Unauthorized)
    );
    let mut successor = binding;
    successor.fence += 1;
    successor.attempt_id = "attempt2".into();
    successor.session_id = "session2".into();
    assert!(host.register(successor).is_ok());
}

#[test]
fn runtime_authority_rejects_oversized_terminal_evidence() {
    let policy = HandoverPrincipalPolicy {
        principal_id: "actor".into(),
        tasks: ["task".to_owned()].into_iter().collect(),
        placement: HandoverPlacement {
            host_id: "host".into(),
            traits: vec![],
            backend: None,
            model: None,
        },
    };
    let host = RuntimeHandoverHost::new(
        vec![policy],
        NonZeroUsize::new(1).unwrap(),
        NonZeroUsize::new(1).unwrap(),
    )
    .unwrap();
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: "attempt".into(),
        session_id: "session".into(),
        host_id: "host".into(),
        fence: 1,
    };
    let cap = host.register(binding.clone()).unwrap();
    let snap = snapshot("session", SessionStatus::Completed);
    assert_eq!(
        cap.publish_terminal(snap.clone(), None),
        Err(HandoverErrorCode::InvalidInput)
    );
    assert_eq!(
        host.verify_report(&actor(), &binding, &snap),
        Err(HandoverErrorCode::Unauthorized)
    );
}
