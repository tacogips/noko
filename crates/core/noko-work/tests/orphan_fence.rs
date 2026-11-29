#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
use noko_store_sqlite::{Tx, session};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, IntentId, TaskId},
    task::Task,
    workstore::{cancel, lease, orphan, schema},
};
use noko_workflow::model::WorkflowId;
use rusqlite::TransactionBehavior;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

#[test]
fn expired_orphan_fences_prior_owner_and_settles_snapshot_atomically() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut db = noko_store_sqlite::schema::open(&path).unwrap();
    let before = Utc.timestamp_opt(100, 0).unwrap();
    let expires = Utc.timestamp_opt(150, 0).unwrap();
    let now = Utc.timestamp_opt(200, 0).unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "title".into(),
        "instruction".into(),
    );
    task.state = TaskState::Running;
    task.fence = 3;
    let attempt = Attempt {
        id: AttemptId::new("attempt").unwrap(),
        task_id: task.id.clone(),
        generation: 1,
        session_id: "session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Running,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::NodeStarted,
            token_digest: "".into(),
            reserved_at: before,
            authorized_at: Some(before),
            node_started_at: Some(before),
            updated_at: before,
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    let id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: before,
        updated_at: before,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let transaction = db
        .connection_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .unwrap();
    let tx = Tx::new(&transaction);
    schema::initialize(&tx, &path.join("runtime-message-log.sqlite")).unwrap();
    session::save(&tx, &snapshot).unwrap();
    transaction
        .execute(
            "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",
            [],
        )
        .unwrap();
    transaction.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,3,'running',?1)", [serde_json::to_string(&task).unwrap()]).unwrap();
    transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,payload_json) VALUES ('session','attempt','task','running','nodeStarted',?1)", [serde_json::to_string(&attempt).unwrap()]).unwrap();
    transaction.execute("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('session',4,'active',?1)", [expires.to_rfc3339()]).unwrap();
    assert!(orphan::fence_orphan(&tx, "session", expires).is_err());
    cancel::request(&tx, "session", cancel::CancellationKind::Cancel).unwrap();
    assert!(orphan::fence_orphan(&tx, "session", now).is_err());
    let unchanged: (i64, String) = transaction
        .query_row(
            "SELECT fence,state FROM work_tasks WHERE id='task'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(unchanged, (3, "running".into()));
    cancel::acknowledge(&tx, "session").unwrap();
    assert_eq!(orphan::fence_orphan(&tx, "session", now).unwrap(), 5);
    assert!(!lease::heartbeat(&tx, "session", 4, now, now + chrono::Duration::minutes(1)).unwrap());
    let updated: (i64, i64, String) = transaction
        .query_row(
            "SELECT fence,version,state FROM work_tasks WHERE id='task'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .unwrap();
    assert_eq!(updated, (5, 2, "running".into()));
    assert_eq!(
        session::load(&tx, &id).unwrap().status,
        SessionStatus::Failed
    );
    assert_eq!(
        transaction
            .query_row::<i64, _, _>(
                "SELECT count(*) FROM work_evidence WHERE id='evidence-attempt-owner-loss'",
                [],
                |row| row.get(0)
            )
            .unwrap(),
        1
    );
    assert!(orphan::fence_orphan(&tx, "session", now).is_err());
    transaction.commit().unwrap();
}
