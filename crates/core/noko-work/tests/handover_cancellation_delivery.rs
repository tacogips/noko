#![cfg(unix)]

mod test_db;
use chrono::{DateTime, Utc};
use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::{TransactionBehavior, params};
use noko_store_sqlite::{Tx, session};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::{
        request::{self, CancellationAdmission, RequestInput},
        schema,
    },
};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::{os::unix::fs::PermissionsExt, path::Path};
use test_db::TestDb;

fn now() -> DateTime<Utc> {
    "2026-12-01T04:00:00Z".parse().unwrap()
}

fn admission<'a>() -> CancellationAdmission<'a> {
    CancellationAdmission {
        request_id: "request",
        task_id: "task",
        attempt_id: "attempt",
        session_id: "session",
        host_id: "host",
        fence: 5,
        now: now(),
    }
}

fn input(immediate: bool) -> RequestInput<'static> {
    RequestInput {
        request_id: "request",
        task_id: "task",
        reason: "move",
        immediate,
        target: None,
        sinks: &[],
        requested_at: now(),
    }
}

fn fixture(root: &Path) {
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut db = noko_store_sqlite::schema::open(root).unwrap();
    let txn = db
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&txn);
    schema::initialize(&tx, &root.join("runtime-message-log.sqlite")).unwrap();
    txn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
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
    txn.execute(
        "INSERT INTO work_tasks VALUES('task','intent',1,5,'running',?1)",
        params![serde_json::to_string(&task).unwrap()],
    )
    .unwrap();
    let attempt = Attempt {
        id: AttemptId::new("attempt").unwrap(),
        task_id: task.id,
        generation: 1,
        session_id: "session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Running,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::NodeStarted,
            token_digest: String::new(),
            reserved_at: now(),
            authorized_at: Some(now()),
            node_started_at: Some(now()),
            updated_at: now(),
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    txn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('session','attempt','task','running',1,'nodeStarted',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
    txn.execute("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES('session',5,'active','2026-12-01T04:01:00Z')", []).unwrap();
    txn.execute(
        "INSERT INTO work_evidence VALUES('evidence-placement-attempt','task','session',?1)",
        params![json!({"kind":"placement","hostId":"host"}).to_string()],
    )
    .unwrap();
    let id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now(),
        updated_at: now(),
        executions: Vec::new(),
        messages: Vec::new(),
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    session::save(&tx, &snapshot).unwrap();
    txn.commit().unwrap();
}

fn connection(root: &Path) -> TestDb {
    TestDb::open(root.join("runtime-message-log.sqlite")).unwrap()
}

fn persist(root: &Path, immediate: bool) {
    let mut conn = connection(root);
    let txn = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    request::request(&Tx::new(&txn), input(immediate)).unwrap();
    txn.commit().unwrap();
}

#[test]
fn only_committed_request_is_visible_after_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fixture(&root);
    let mut conn = connection(&root);
    let txn = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let first = request::request(&Tx::new(&txn), input(true)).unwrap();
    let mut replay = input(false);
    replay.request_id = "other";
    assert_eq!(request::request(&Tx::new(&txn), replay).unwrap(), first);
    assert!(
        request::committed_immediate_cancellation(&root, admission())
            .unwrap()
            .is_none()
    );
    drop(txn);
    assert!(
        request::committed_immediate_cancellation(&root, admission())
            .unwrap()
            .is_none()
    );
    persist(&root, true);
    drop(conn);
    let admitted = request::committed_immediate_cancellation(&root, admission())
        .unwrap()
        .unwrap();
    assert_eq!(admitted.request_id, "request");
    let _reopened = connection(&root);
    assert!(
        request::committed_immediate_cancellation(&root, admission())
            .unwrap()
            .is_some()
    );
}

#[test]
fn mismatched_runtime_authority_is_denied() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fixture(&root);
    persist(&root, true);
    assert!(
        request::committed_immediate_cancellation(
            &root,
            CancellationAdmission {
                task_id: "other",
                ..admission()
            }
        )
        .is_err()
    );
    assert!(
        request::committed_immediate_cancellation(
            &root,
            CancellationAdmission {
                attempt_id: "other",
                ..admission()
            }
        )
        .is_err()
    );
    for candidate in [
        CancellationAdmission {
            request_id: "other",
            ..admission()
        },
        CancellationAdmission {
            session_id: "other",
            ..admission()
        },
        CancellationAdmission {
            host_id: "other",
            ..admission()
        },
        CancellationAdmission {
            fence: 4,
            ..admission()
        },
        CancellationAdmission {
            now: "2026-12-01T04:01:00Z".parse().unwrap(),
            ..admission()
        },
    ] {
        assert!(
            request::committed_immediate_cancellation(&root, candidate)
                .unwrap()
                .is_none()
        );
    }
}

#[test]
fn persisted_denials_are_checked_on_each_read() {
    for sql in [
        "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status','completed')",
        "UPDATE work_tasks SET state='succeeded',payload_json=json_set(payload_json,'$.state','succeeded')",
        "UPDATE work_attempts SET state='terminal',payload_json=json_set(payload_json,'$.state','terminal')",
        "UPDATE work_attempts SET superseded_by_fence=6,payload_json=json_set(payload_json,'$.supersededByFence',6)",
        "UPDATE work_handover_requests SET payload_json=json_set(payload_json,'$.requestId','other')",
        "UPDATE work_handover_requests SET payload_json=json_set(payload_json,'$.immediate',json('false'))",
        "UPDATE work_leases SET state='released'",
        "UPDATE work_leases SET fence=6",
        "DELETE FROM work_evidence",
        "UPDATE work_handover_requests SET consumed=1",
        "UPDATE work_cancellations SET pending=0",
        "UPDATE work_cancellations SET pending_handover=0",
        "UPDATE work_cancellations SET cancellation_kind='stop'",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fixture(&root);
        persist(&root, true);
        connection(&root).execute(sql, params![]).unwrap();
        assert!(
            request::committed_immediate_cancellation(&root, admission())
                .unwrap()
                .is_none(),
            "{sql}"
        );
    }
    for sql in [
        "UPDATE work_tasks SET fence=6",
        "UPDATE work_attempts SET state='succeeded'",
        "UPDATE work_tasks SET state='succeeded'",
        "UPDATE work_evidence SET payload_json='{' ",
        "DROP TABLE work_leases",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fixture(&root);
        persist(&root, true);
        connection(&root).execute(sql, params![]).unwrap();
        assert!(
            request::committed_immediate_cancellation(&root, admission()).is_err(),
            "{sql}"
        );
    }
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fixture(&root);
    persist(&root, false);
    assert!(
        request::committed_immediate_cancellation(&root, admission())
            .unwrap()
            .is_none()
    );
}
