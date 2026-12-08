#![cfg(unix)]
use chrono::{DateTime, TimeZone, Utc};
use noko_session::model::{FailureKind, SessionId, SessionSnapshot, SessionStatus};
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
    let at = |seconds| Utc.timestamp_opt(seconds, 0).unwrap();
    assert_orphan_fences(at(100), at(200));
}

#[test]
fn lease_is_fenceable_at_its_exact_expiry() {
    let at = |seconds| Utc.timestamp_opt(seconds, 0).unwrap();
    assert_orphan_fences(at(100), at(150));
}

#[test]
fn snapshot_from_a_faster_clock_does_not_block_fencing() {
    let at = |seconds| Utc.timestamp_opt(seconds, 0).unwrap();
    assert_orphan_fences(at(900), at(200));
}

/// The lease expires at second 150.
fn assert_orphan_fences(updated_at: DateTime<Utc>, now: DateTime<Utc>) {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let mut db = noko_store_sqlite::schema::open(&path).unwrap();
    let before = Utc.timestamp_opt(100, 0).unwrap();
    let expires = Utc.timestamp_opt(150, 0).unwrap();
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
        updated_at,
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
    let live = expires - chrono::Duration::milliseconds(1);
    assert!(orphan::fence_orphan(&tx, "session", live).is_err());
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
    assert_eq!(
        session::load(&tx, &id).unwrap().updated_at,
        now.max(updated_at)
    );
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

#[test]
fn exact_handover_reconciliation_is_atomic_and_durable() {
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
    transaction.execute("INSERT INTO work_leases(session_id,fence,state,expires_at) VALUES ('session',3,'active',?1)", [expires.to_rfc3339()]).unwrap();
    transaction.execute("INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES ('evidence-placement-attempt','task','session',?1)", [json!({"kind":"placement","hostId":"host"}).to_string()]).unwrap();
    let record = noko_work::workstore::request::request(
        &tx,
        noko_work::workstore::request::RequestInput {
            request_id: "request",
            task_id: "task",
            reason: "handover",
            immediate: true,
            target: None,
            sinks: &[],
            requested_at: before,
        },
    )
    .unwrap();
    assert_eq!(record.attempt_id, "attempt");
    let input = |request_id, task_id, attempt_id, session_id, host_id, fence, now| {
        orphan::ReconcileExpiredOwner {
            request_id,
            task_id,
            attempt_id,
            session_id,
            host_id,
            fence,
            now,
        }
    };
    for candidate in [
        input("wrong", "task", "attempt", "session", "host", 3, now),
        input("request", "wrong", "attempt", "session", "host", 3, now),
        input("request", "task", "wrong", "session", "host", 3, now),
        input("request", "task", "attempt", "wrong", "host", 3, now),
        input("request", "task", "attempt", "session", "wrong", 3, now),
        input("request", "task", "attempt", "session", "host", 4, now),
        input(
            "request",
            "task",
            "attempt",
            "session",
            "host",
            3,
            expires - chrono::Duration::milliseconds(1),
        ),
    ] {
        assert!(orphan::reconcile_expired_owner(&tx, candidate).is_err());
    }
    for kind in ["cancel", "stop", "reject", "rerun", "recover"] {
        transaction
            .execute(
                "UPDATE work_cancellations SET cancellation_kind=?1 WHERE session_id='session'",
                [kind],
            )
            .unwrap();
        assert!(
            orphan::reconcile_expired_owner(
                &tx,
                input("request", "task", "attempt", "session", "host", 3, now)
            )
            .is_err()
        );
        let unchanged: (i64, i64, String) = transaction.query_row("SELECT pending,pending_handover,cancellation_kind FROM work_cancellations WHERE session_id='session'", [], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap();
        assert_eq!(unchanged, (1, 1, kind.into()));
    }
    transaction
        .execute(
            "UPDATE work_cancellations SET cancellation_kind='handover' WHERE session_id='session'",
            [],
        )
        .unwrap();
    transaction.execute("UPDATE work_handover_requests SET payload_json=json_set(payload_json,'$.immediate',json('false')) WHERE id='request'", []).unwrap();
    assert!(
        orphan::reconcile_expired_owner(
            &tx,
            input("request", "task", "attempt", "session", "host", 3, now)
        )
        .is_err()
    );
    transaction.execute("UPDATE work_handover_requests SET payload_json=json_set(payload_json,'$.immediate',json('true')) WHERE id='request'", []).unwrap();
    let mut failed = snapshot.clone();
    failed.status = SessionStatus::Failed;
    failed.updated_at = now;
    assert!(session::save(&tx, &failed).is_err());
    transaction.execute("INSERT INTO workflow_nested_invocations(invocation_key,parent_session_id,child_session_id,entry_json) VALUES ('journal-key','session','child','{\"phase\":\"reserved\"}')", []).unwrap();
    let rows = || -> String {
        transaction.query_row("SELECT json_object('task',(SELECT json_group_array(json_array(id,version,fence,state,payload_json)) FROM work_tasks),'attempt',(SELECT json_group_array(json_array(session_id,state,launch_phase,payload_json)) FROM work_attempts),'lease',(SELECT json_group_array(json_array(session_id,fence,state,expires_at)) FROM work_leases),'evidence',(SELECT json_group_array(json_array(id,task_id,session_id,payload_json)) FROM work_evidence),'snapshot',(SELECT json_group_array(json_array(session_id,header_json)) FROM workflow_runtime_snapshots),'journal',(SELECT json_group_array(json_array(invocation_key,parent_session_id,child_session_id,entry_json)) FROM workflow_nested_invocations),'journalRefs',(SELECT json_group_array(json_array(invocation_key,root_session_id,payload_sha256,role)) FROM workflow_nested_invocation_refs))", [], |r| r.get(0)).unwrap()
    };
    let before_failure = rows();
    transaction.execute_batch("CREATE TEMP TRIGGER reject_owner_loss BEFORE INSERT ON work_evidence WHEN NEW.id='evidence-attempt-owner-loss' BEGIN SELECT RAISE(ABORT, 'reject evidence'); END;").unwrap();
    assert!(
        orphan::reconcile_expired_owner(
            &tx,
            input("request", "task", "attempt", "session", "host", 3, now)
        )
        .is_err()
    );
    assert_eq!(rows(), before_failure);
    let flags: (i64, i64, i64) = transaction.query_row("SELECT pending,pending_handover,(SELECT consumed FROM work_handover_requests WHERE id='request') FROM work_cancellations WHERE session_id='session'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).unwrap();
    assert_eq!(flags, (1, 1, 0));
    assert_eq!(
        session::load(&tx, &id).unwrap().status,
        SessionStatus::Running
    );
    assert_eq!(
        transaction
            .query_row::<i64, _, _>(
                "SELECT count(*) FROM work_evidence WHERE id='evidence-attempt-owner-loss'",
                [],
                |r| r.get(0)
            )
            .unwrap(),
        0
    );
    transaction
        .execute_batch("DROP TRIGGER reject_owner_loss")
        .unwrap();
    assert_eq!(
        orphan::reconcile_expired_owner(
            &tx,
            input("request", "task", "attempt", "session", "host", 3, now)
        )
        .unwrap(),
        4
    );
    assert!(
        orphan::reconcile_expired_owner(
            &tx,
            input("request", "task", "attempt", "session", "host", 3, now)
        )
        .is_err()
    );
    transaction.commit().unwrap();
    drop(db);
    let mut db = noko_store_sqlite::schema::open(&path).unwrap();
    {
        let transaction = db.connection_mut().transaction().unwrap();
        let reopened = session::load(&Tx::new(&transaction), &id).unwrap();
        assert_eq!(reopened.status, SessionStatus::Failed);
        assert_eq!(
            reopened.failure_kind,
            Some(FailureKind::Unknown("leaseLost".into()))
        );
    }
    let conn = db.connection();
    let persisted: (i64, i64, i64, String) = conn.query_row("SELECT c.pending,c.pending_handover,r.consumed,e.payload_json FROM work_cancellations c JOIN work_handover_requests r ON r.session_id=c.session_id JOIN work_evidence e ON e.session_id=c.session_id AND e.id='evidence-attempt-owner-loss' WHERE c.session_id='session'", [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).unwrap();
    assert_eq!((persisted.0, persisted.1, persisted.2), (0, 0, 1));
    let evidence: serde_json::Value = serde_json::from_str(&persisted.3).unwrap();
    assert_eq!(evidence["requestId"], "request");
    assert_eq!(evidence["handoverDisposition"], "ownerLoss");
    assert_eq!(
        conn.query_row::<i64, _, _>("SELECT count(*) FROM work_handovers", [], |r| r.get(0))
            .unwrap(),
        0
    );
}
