use super::release_failed_attempt;
use chrono::{TimeZone, Utc};
use noko_session::model::{SessionId, SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{Tx, session};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, IntentId, TaskId},
    task::Task,
    workstore::{lease, schema},
};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

#[test]
fn failed_attempt_release_is_fenced_and_credential_guarded() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut db = noko_store_sqlite::schema::open(&path).unwrap();
    let before = Utc.timestamp_opt(100, 0).unwrap();
    let expires = Utc::now() + chrono::TimeDelta::minutes(5);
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
    let transaction = db.connection_mut().transaction().unwrap();
    let tx = Tx::new(&transaction);
    schema::initialize(&tx, &path.join("runtime-message-log.sqlite")).unwrap();
    session::save(&tx, &snapshot).unwrap();
    transaction
        .execute(
            "INSERT INTO work_intents(id,payload_json) VALUES ('intent','{}')",
            [],
        )
        .unwrap();
    transaction.execute("INSERT INTO work_tasks(id,intent_id,version,fence,state,payload_json) VALUES ('task','intent',1,3,'running',?1)", params![serde_json::to_string(&task).unwrap()]).unwrap();
    transaction.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,launch_phase,payload_json) VALUES ('session','attempt','task','running','nodeStarted',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
    transaction.execute("INSERT INTO work_leases(session_id,fence,state,expires_at,credential_digest) VALUES ('session',3,'active',?1,?2)", params![expires.to_rfc3339(), lease::credential_digest(b"test-credential")]).unwrap();
    transaction.commit().unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(db);
    assert!(release_failed_attempt(&store, "session", "attempt", 3, b"wrong").is_err());
    assert!(release_failed_attempt(&store, "session", "attempt", 4, b"test-credential").is_err());
    assert!(release_failed_attempt(&store, "session", "attempt", 3, b"test-credential").is_ok());
    let snapshot = noko_session::SessionStore::load(&store, &id).unwrap();
    assert_eq!(snapshot.status, SessionStatus::Failed);
    let db = noko_work::workstore::open_read_only(&path)
        .unwrap()
        .unwrap();
    let state: String = db
        .connection()
        .query_row(
            "SELECT state FROM work_leases WHERE session_id='session'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(state, "fenced");
}
