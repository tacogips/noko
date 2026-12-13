#![cfg(unix)]
mod test_db;
use chrono::{TimeZone, Utc};
use noko_session::{RuntimeTx, SessionId, SessionSnapshot, SessionStatus, StoreError};
use noko_specialist::{
    dispatch::{self, LaunchPhase},
    store,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::model::WorkflowId;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;
use test_db::TestDb;

fn snapshot(id: &str) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let time = Utc.timestamp_opt(1, 0).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

#[test]
fn shared_transaction_commits_and_rolls_back_dispatch_and_snapshot() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    db.immediate_transaction(|tx| {
        store::init_schema_tx(tx).unwrap();
        Ok(())
    })
    .unwrap();
    db.immediate_transaction(|tx| {
        dispatch::reserve_dispatch_tx(tx, "ok", "task", &snapshot("child-ok")).unwrap();
        assert!(dispatch::advance_launch_phase_tx(tx, "ok", LaunchPhase::MonitorBound).is_err());
        dispatch::advance_launch_phase_tx(tx, "ok", LaunchPhase::LaunchAuthorized).unwrap();
        dispatch::advance_launch_phase_tx(tx, "ok", LaunchPhase::MonitorBound).unwrap();
        Ok(())
    })
    .unwrap();
    let rolled_back = db.immediate_transaction::<()>(|tx| {
        dispatch::reserve_dispatch_tx(tx, "rollback", "task", &snapshot("child-rollback")).unwrap();
        Err(StoreError::Backend("rollback".into()))
    });
    assert!(rolled_back.is_err());
    db.transaction(|tx| {
        assert!(
            tx.load_snapshot_tx(&SessionId::new("child-ok").unwrap())
                .is_ok()
        );
        assert!(
            tx.load_snapshot_tx(&SessionId::new("child-rollback").unwrap())
                .is_err()
        );
        let count: i64 = tx
            .connection()
            .query_row(
                "SELECT count(*) FROM specialist_dispatches WHERE dispatch_id='rollback'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
        Ok(())
    })
    .unwrap();
}

#[test]
fn task_capacity_versions_and_principal_visibility() {
    let mut conn = TestDb::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = noko_store_sqlite::Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    assert!(store::ingest_request_tx(&mut tx, "one", "alice", b"one", now).unwrap());
    assert!(!store::ingest_request_tx(&mut tx, "one", "alice", b"one", now).unwrap());
    assert!(matches!(
        store::ingest_request_tx(&mut tx, "one", "alice", b"other", now),
        Err(store::SpecialistError::Conflict(_))
    ));
    store::ingest_request_tx(&mut tx, "two", "bob", b"two", now).unwrap();
    store::claim_tx(&mut tx, "one", 0, "worker", 1, now).unwrap();
    assert!(matches!(
        store::claim_tx(&mut tx, "two", 0, "worker", 1, now),
        Err(store::SpecialistError::CapacityExceeded)
    ));
    assert!(matches!(
        store::transition_tx(
            &mut tx,
            "one",
            0,
            store::TaskState::Queued,
            store::TaskState::Running,
            now
        ),
        Err(store::SpecialistError::TaskVersionConflict)
    ));
    store::transition_tx(
        &mut tx,
        "one",
        1,
        store::TaskState::Queued,
        store::TaskState::Running,
        now,
    )
    .unwrap();
    let rows = noko_specialist::status_reply::recent_tasks_tx(&tx, "alice", None).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].task_id, "one");
    assert_eq!(rows[0].version, 2);
}

#[test]
fn outbox_tracks_versions_and_capacity_reopen_is_optimistic() {
    let mut conn = TestDb::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = noko_store_sqlite::Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    store::ingest_request_tx(&mut tx, "wait", "alice", b"request", now).unwrap();
    store::mark_capacity_wait_tx(&mut tx, "wait", 0, now).unwrap();
    assert!(matches!(
        store::reopen_capacity_wait_tx(&mut tx, "wait", 0, now),
        Err(store::SpecialistError::TaskVersionConflict)
    ));
    store::reopen_capacity_wait_tx(&mut tx, "wait", 1, now).unwrap();
    let events: i64 = tx
        .connection()
        .query_row(
            "SELECT count(*) FROM specialist_outbox WHERE task_id='wait'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(events, 3);
    let wait: bool = tx
        .connection()
        .query_row(
            "SELECT capacity_wait FROM specialist_tasks WHERE task_id='wait'",
            [],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )
        .unwrap();
    assert!(!wait);
}

#[test]
fn status_limits_and_continuations_are_stable() {
    use noko_specialist::status_reply;
    let mut conn = TestDb::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = noko_store_sqlite::Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    for i in 0..25 {
        store::ingest_request_tx(&mut tx, &format!("task-{i:02}"), "alice", b"payload", now)
            .unwrap();
    }
    store::ingest_request_tx(&mut tx, "private", "bob", b"payload", now).unwrap();
    assert_eq!(
        status_reply::recent_tasks_tx(&tx, "alice", None)
            .unwrap()
            .len(),
        20
    );
    assert!(
        status_reply::recent_tasks_tx(&tx, "alice", Some("private"))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        status_reply::recent_tasks_tx(&tx, "alice", Some("task-00"))
            .unwrap()
            .len(),
        1
    );
    let id = status_reply::deterministic_id(&["clarify", "task-00"]);
    assert_eq!(id, status_reply::deterministic_id(&["clarify", "task-00"]));
    assert_ne!(id, status_reply::deterministic_id(&["clarifytask-00"]));
    assert!(status_reply::enqueue_continuation_tx(&mut tx, &id, "task-00", "answer").unwrap());
    assert!(!status_reply::enqueue_continuation_tx(&mut tx, &id, "task-00", "answer").unwrap());
    assert!(matches!(
        status_reply::enqueue_continuation_tx(&mut tx, &id, "task-00", "different"),
        Err(store::SpecialistError::Conflict(_))
    ));
    status_reply::set_cursor_tx(&mut tx, "provider", "cursor").unwrap();
    assert_eq!(
        status_reply::get_cursor_tx(&tx, "provider")
            .unwrap()
            .as_deref(),
        Some("cursor")
    );
}

#[test]
fn snapshot_failure_propagated_from_reservation_rolls_back_dispatch() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    db.immediate_transaction(|tx| {
        tx.connection().execute_batch("CREATE TRIGGER reject_child BEFORE INSERT ON workflow_runtime_snapshots WHEN NEW.session_id='bad-child' BEGIN SELECT RAISE(ABORT,'injected failure'); END;").unwrap();
        Ok(())
    }).unwrap();
    let result = specialist
        .immediate(|tx| dispatch::reserve_dispatch_tx(tx, "bad", "task", &snapshot("bad-child")));
    assert!(result.is_err());
    db.transaction(|tx| {
        let count: i64 = tx
            .connection()
            .query_row(
                "SELECT count(*) FROM specialist_dispatches WHERE dispatch_id='bad'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
        assert!(
            tx.load_snapshot_tx(&SessionId::new("bad-child").unwrap())
                .is_err()
        );
        Ok(())
    })
    .unwrap();
}

#[test]
fn reopen_restarts_launch_gates_and_started_dispatch_stays_fenced() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    specialist
        .immediate(|tx| {
            dispatch::reserve_dispatch_tx(tx, "dispatch", "task", &snapshot("child"))?;
            dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::LaunchAuthorized)?;
            dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::MonitorBound)?;
            dispatch::reopen_unstarted_tx(tx, "dispatch")?;
            assert!(
                dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::MonitorBound)
                    .is_err()
            );
            dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::LaunchAuthorized)?;
            dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::MonitorBound)?;
            dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::NodeStarted)?;
            assert!(dispatch::reopen_unstarted_tx(tx, "dispatch").is_err());
            assert!(
                dispatch::advance_launch_phase_tx(tx, "dispatch", LaunchPhase::LaunchAuthorized)
                    .is_err()
            );
            Ok(())
        })
        .unwrap();
}

#[test]
fn task_mutation_does_not_precede_earlier_enqueued_event() {
    let mut conn = TestDb::open_in_memory().unwrap();
    let transaction = conn.transaction().unwrap();
    let mut tx = noko_store_sqlite::Tx::new(&transaction);
    store::init_schema_tx(&mut tx).unwrap();
    store::ingest_request_tx(
        &mut tx,
        "task",
        "alice",
        b"payload",
        Utc.timestamp_opt(1, 0).unwrap(),
    )
    .unwrap();
    tx.connection().execute("INSERT INTO specialist_outbox(task_id,destination,payload,created_at) VALUES('task','alice','prior','1970-01-01T00:00:02Z')",[]).unwrap();
    store::claim_tx(
        &mut tx,
        "task",
        0,
        "owner",
        1,
        Utc.timestamp_opt(3, 0).unwrap(),
    )
    .unwrap();
    let entries: Vec<String> = tx
        .connection()
        .prepare(
            "SELECT payload FROM specialist_outbox WHERE task_id='task' ORDER BY created_at,seq",
        )
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(entries.get(1).map(String::as_str), Some("prior"));
}

#[test]
fn concurrent_claims_obey_owner_capacity() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    specialist
        .ingest_request("a", "principal", b"a", now)
        .unwrap();
    specialist
        .ingest_request("b", "principal", b"b", now)
        .unwrap();
    let barrier = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        let a = scope.spawn(|| {
            barrier.wait();
            specialist.claim("a", 0, "owner", 1, now)
        });
        let b = scope.spawn(|| {
            barrier.wait();
            specialist.claim("b", 0, "owner", 1, now)
        });
        let results = [a.join().unwrap(), b.join().unwrap()];
        assert_eq!(results.iter().filter(|r| r.is_ok()).count(), 1);
        assert_eq!(
            results
                .iter()
                .filter(|r| matches!(r, Err(store::SpecialistError::CapacityExceeded)))
                .count(),
            1
        );
    });
}

#[test]
fn reopen_rejects_running_child_or_created_child_with_execution() {
    use noko_session::{ExecutionId, ExecutionStatus, StepExecution};
    use noko_workflow::model::ids::{NodeId, StepId};
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    specialist
        .immediate(|tx| {
            let mut running = snapshot("running-child");
            dispatch::reserve_dispatch_tx(tx, "running-dispatch", "task", &running)?;
            running.status = SessionStatus::Running;
            tx.save_snapshot_tx(&running)
                .map_err(|e| store::SpecialistError::Store(e.to_string()))?;
            assert!(matches!(
                dispatch::reopen_unstarted_tx(tx, "running-dispatch"),
                Err(store::SpecialistError::InvalidTransition)
            ));

            let mut executed = snapshot("executed-child");
            dispatch::reserve_dispatch_tx(tx, "executed-dispatch", "task", &executed)?;
            executed.executions.push(StepExecution {
                execution_id: ExecutionId::new("execution").unwrap(),
                step_id: StepId::new("step").unwrap(),
                node_id: NodeId::new("node").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Running,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: json!({}),
                accepted_output: None,
                output_digest: None,
                started_at: executed.created_at,
                completed_at: None,
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: json!({}),
            });
            tx.save_snapshot_tx(&executed)
                .map_err(|e| store::SpecialistError::Store(e.to_string()))?;
            assert!(matches!(
                dispatch::reopen_unstarted_tx(tx, "executed-dispatch"),
                Err(store::SpecialistError::InvalidTransition)
            ));
            Ok(())
        })
        .unwrap();
}

#[test]
fn facade_tx_methods_participate_in_caller_rollback() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    let result = db.immediate_transaction::<()>(|tx| {
        specialist
            .ingest_request_tx(tx, "caller", "principal", b"payload", now)
            .unwrap();
        specialist
            .claim_tx(tx, "caller", 0, "owner", 1, now)
            .unwrap();
        Err(StoreError::Backend("rollback".into()))
    });
    assert!(result.is_err());
    db.transaction(|tx| {
        let count: i64 = tx
            .connection()
            .query_row(
                "SELECT count(*) FROM specialist_tasks WHERE task_id='caller'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
        Ok(())
    })
    .unwrap();
}

#[test]
fn monitor_polls_follow_dispatch_and_task_lifecycle() {
    use noko_specialist::monitor::{self, MonitorDecision};
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    specialist
        .immediate(|tx| {
            specialist.ingest_request_tx(tx, "task", "principal", b"payload", now)?;
            specialist.reserve_dispatch_tx(tx, "dispatch", "task", &snapshot("child"))?;
            monitor::create_monitor_tx(tx, "dispatch", b"control")?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "dispatch", b"control", now)?,
                MonitorDecision::AwaitingBinding
            );
            specialist.advance_launch_phase_tx(tx, "dispatch", LaunchPhase::LaunchAuthorized)?;
            specialist.advance_launch_phase_tx(tx, "dispatch", LaunchPhase::MonitorBound)?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "dispatch", b"control", now)?,
                MonitorDecision::Proceed
            );
            specialist.transition_tx(
                tx,
                "task",
                0,
                store::TaskState::Queued,
                store::TaskState::CancelRequested,
                now,
            )?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "dispatch", b"control", now)?,
                MonitorDecision::Cancel
            );
            Ok(())
        })
        .unwrap();
}
