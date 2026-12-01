#![cfg(unix)]

use noko_clock::FakeClock;
use noko_runner::{
    attempt::{TeardownOptions, TeardownResult, supervise_attempt},
    dispatch::{
        AttemptEventSink, AttemptExecutionContext, LegacyTeardownPolicy, ObservedBackendEvent,
    },
    supervisor::RaceOutcome,
};
use noko_session::{
    AdapterFuture, ExecutionId, SessionEnvelope, SessionId, SessionSnapshot, SessionStatus,
    StepEnvelope,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::model::{StepId, WorkflowId};
use std::{os::unix::fs::PermissionsExt, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

struct Sink;
impl AttemptEventSink for Sink {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn synthetic_supervision_only_settles_proven_completion() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let id = SessionId::new("session").unwrap();
    let now = chrono::Utc::now();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("wf").unwrap(),
        status: SessionStatus::Created,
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
    store
        .create_owned_snapshot(&snapshot, "owner", "workflow")
        .unwrap();
    let make_context = |attempt: &ExecutionId| AttemptExecutionContext {
        session_envelope: SessionEnvelope {
            session_id: id.clone(),
        },
        step_envelope: StepEnvelope {
            execution_id: attempt.clone(),
            step_id: StepId::new("step").unwrap(),
        },
        cancel: CancellationToken::new(),
        teardown_timeout: std::time::Duration::from_secs(1),
        events: Arc::new(Sink),
    };
    let first = ExecutionId::new("first").unwrap();
    store.reserve_attempt_proof(&id, "owner", &first).unwrap();
    let result = supervise_attempt(
        Arc::new(FakeClock::new(now)),
        CancellationToken::new(),
        make_context(&first),
        None,
        CancellationToken::new(),
        TeardownOptions {
            policy: LegacyTeardownPolicy::Monitored,
            timeout: Duration::from_secs(1),
        },
        async { 42 },
    )
    .await;
    assert_eq!(result.outcome, RaceOutcome::NormalCompletion);
    assert!(result.completion.unwrap().is_ok());
    store.settle_attempt_proof(&id, "owner", &first).unwrap();
    let second = ExecutionId::new("second").unwrap();
    store.reserve_attempt_proof(&id, "owner", &second).unwrap();
    let cancel = CancellationToken::new();
    cancel.cancel();
    let result = supervise_attempt(
        Arc::new(FakeClock::new(now)),
        cancel,
        make_context(&second),
        None,
        CancellationToken::new(),
        TeardownOptions {
            policy: LegacyTeardownPolicy::Unverified,
            timeout: Duration::from_secs(1),
        },
        std::future::pending::<()>(),
    )
    .await;
    assert_eq!(result.outcome, RaceOutcome::ParentCancel);
    assert_eq!(result.teardown, TeardownResult::Unverified);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert!(
        reopened
            .immediate_transaction(|tx| attempt_proof::require_settled(tx, &id, "owner"))
            .is_err()
    );
    assert!(
        reopened
            .settle_attempt_proof(&id, "other", &second)
            .is_err()
    );
    assert!(reopened.settle_attempt_proof(&id, "owner", &first).is_err());
    assert!(
        reopened
            .immediate_transaction(|tx| attempt_proof::require_settled(tx, &id, "owner"))
            .is_err()
    );
}
