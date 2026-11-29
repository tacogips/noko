#![cfg(unix)]
use chrono::{TimeZone, Utc};
use noko_session::{
    ExecutionId, ExecutionStatus, RuntimeTx, SessionId, SessionSnapshot, SessionStatus,
    StepExecution,
};
use noko_specialist::{
    dispatch::{self, LaunchPhase},
    monitor::{self, MonitorDecision},
    store::{self, SpecialistError},
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::model::{
    WorkflowId,
    ids::{NodeId, StepId},
};
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

fn snapshot(id: &str) -> SessionSnapshot {
    let id = SessionId::new(id).unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

#[test]
fn reservation_conflicts_preserve_existing_sessions() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    specialist
        .immediate(|tx| {
            dispatch::reserve_dispatch_tx(tx, "d1", "task", &snapshot("child"))?;
            assert!(matches!(
                dispatch::reserve_dispatch_tx(tx, "d2", "task", &snapshot("child")),
                Err(SpecialistError::Conflict(_))
            ));
            assert!(matches!(
                dispatch::reserve_dispatch_tx(tx, "d1", "task", &snapshot("other")),
                Err(SpecialistError::Conflict(_))
            ));
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::LaunchAuthorized)?;
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::MonitorBound)?;
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::NodeStarted)?;
            let mut running = snapshot("child");
            running.status = SessionStatus::Running;
            running.executions.push(StepExecution {
                execution_id: ExecutionId::new("execution").unwrap(),
                step_id: StepId::new("step").unwrap(),
                node_id: NodeId::new("node").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Running,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: json!({"input": "preserve"}),
                accepted_output: None,
                output_digest: None,
                started_at: running.created_at,
                completed_at: None,
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: json!({}),
            });
            tx.save_snapshot_tx(&running)
                .map_err(|e| SpecialistError::Store(e.to_string()))?;
            assert!(matches!(
                dispatch::reserve_dispatch_tx(tx, "d2", "task", &snapshot("child")),
                Err(SpecialistError::Conflict(_))
            ));
            let saved = tx.load_snapshot_tx(&running.session_id).unwrap();
            assert_eq!(saved.status, SessionStatus::Running);
            assert_eq!(saved.executions.len(), 1);
            assert_eq!(
                saved.executions[0].input_snapshot,
                json!({"input": "preserve"})
            );
            let mut standalone = running.clone();
            standalone.session_id = SessionId::new("existing").unwrap();
            standalone.root_session_id = standalone.session_id.clone();
            tx.save_snapshot_tx(&standalone)
                .map_err(|e| SpecialistError::Store(e.to_string()))?;
            assert!(matches!(
                dispatch::reserve_dispatch_tx(tx, "d3", "task", &snapshot("existing")),
                Err(SpecialistError::Conflict(_))
            ));
            let saved = tx.load_snapshot_tx(&standalone.session_id).unwrap();
            assert_eq!(saved.status, SessionStatus::Running);
            assert_eq!(saved.executions.len(), 1);
            let count: i64 = tx.connection().query_row(
                "SELECT count(*) FROM specialist_dispatches",
                [],
                |r| r.get(0),
            )?;
            assert_eq!(count, 1);
            Ok(())
        })
        .unwrap();
}

#[test]
fn reopening_revokes_monitor_and_allows_rebinding() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    let specialist = store::SqliteSpecialistStore::new(&db);
    specialist.init_schema().unwrap();
    let now = Utc.timestamp_opt(1, 0).unwrap();
    specialist
        .immediate(|tx| {
            store::ingest_request_tx(tx, "task", "principal", b"payload", now)?;
            dispatch::reserve_dispatch_tx(tx, "d1", "task", &snapshot("child"))?;
            monitor::create_monitor_tx(tx, "d1", b"old-test-token")?;
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::LaunchAuthorized)?;
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::MonitorBound)?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "d1", b"old-test-token", now)?,
                MonitorDecision::Proceed
            );
            let heartbeat: Option<String> = tx.connection().query_row(
                "SELECT heartbeat_at FROM specialist_monitors WHERE dispatch_id='d1'",
                [],
                |r| r.get(0),
            )?;
            assert!(heartbeat.is_some());
            dispatch::reopen_unstarted_tx(tx, "d1")?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "d1", b"old-test-token", now)?,
                MonitorDecision::Reject
            );
            let count: i64 = tx.connection().query_row(
                "SELECT count(*) FROM specialist_monitors WHERE dispatch_id='d1'",
                [],
                |r| r.get(0),
            )?;
            assert_eq!(count, 0);
            monitor::create_monitor_tx(tx, "d1", b"new-test-token")?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "d1", b"new-test-token", now)?,
                MonitorDecision::AwaitingBinding
            );
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::LaunchAuthorized)?;
            dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::MonitorBound)?;
            assert_eq!(
                monitor::poll_monitor_tx(tx, "d1", b"new-test-token", now)?,
                MonitorDecision::Proceed
            );
            assert_eq!(
                monitor::poll_monitor_tx(tx, "d1", b"old-test-token", now)?,
                MonitorDecision::Reject
            );
            Ok(())
        })
        .unwrap();
}

#[test]
fn standalone_schema_reopen_and_existing_schema_uniqueness() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let db =
        SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
    db.immediate_transaction(|tx| {
        tx.connection().execute_batch("CREATE TABLE specialist_dispatches (dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, child_session_id TEXT NOT NULL, state TEXT NOT NULL, launch_phase INTEGER NOT NULL);").unwrap();
        dispatch::init_dispatch_schema_tx(tx).unwrap();
        dispatch::reserve_dispatch_tx(tx, "d1", "task", &snapshot("child")).unwrap();
        assert!(tx.connection().execute("INSERT INTO specialist_dispatches VALUES('d2','task','child','prepared',0)", []).is_err());
        dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::LaunchAuthorized).unwrap();
        dispatch::reopen_unstarted_tx(tx, "d1").unwrap();
        dispatch::advance_launch_phase_tx(tx, "d1", LaunchPhase::LaunchAuthorized).unwrap();
        Ok(())
    }).unwrap();
}
