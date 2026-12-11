#![cfg(unix)]
use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    ClaimedSessionStore, ExecutionId, ExecutionStatus, InvocationKey, LocalFanoutBranch,
    LocalFanoutWave, NestedInvocationKind, NestedReservation, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution,
};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

struct Synthetic(AtomicUsize);
impl StepExecutionDriver for Synthetic {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(StagedStepOutput {
                accepted_output: json!({"ok":true}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
fn snapshot(id: SessionId, parent: Option<SessionId>) -> SessionSnapshot {
    let now = chrono::Utc::now();
    SessionSnapshot {
        session_id: id,
        root_session_id: SessionId::new("parent").unwrap(),
        parent_session_id: parent,
        workflow_id: WorkflowId::new("demo").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("n").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}
#[tokio::test]
async fn admitted_child_runs_through_normal_claimed_runner_and_reopens() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let parent = snapshot(SessionId::new("parent").unwrap(), None);
    attempt_proof::create_claimed(
        &store,
        &parent,
        "owner",
        "demo",
        &json!({}),
        "parent-generation",
    )
    .unwrap();
    let execution_id = ExecutionId::new("parent-execution").unwrap();
    let mut active = parent.clone();
    active.status = SessionStatus::Running;
    active.executions.push(StepExecution {
        execution_id: execution_id.clone(),
        step_id: StepId::new("n").unwrap(),
        node_id: NodeId::new("n").unwrap(),
        attempt: 1,
        status: ExecutionStatus::Running,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: json!({}),
        accepted_output: None,
        output_digest: None,
        started_at: parent.created_at,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    });
    attempt_proof::transfer(
        &store,
        &parent,
        &active,
        "owner",
        "parent-generation",
        &execution_id,
    )
    .unwrap();
    let mut staged = active.clone();
    staged.executions[0].accepted_output = Some(json!({"items":["value"]}));
    staged.executions[0].set_pending_route_publication(json!({}));
    attempt_proof::settle_claimed(
        &store,
        &active,
        &staged,
        "owner",
        "parent-generation",
        &execution_id,
    )
    .unwrap();
    let key = InvocationKey::derive(&parent.session_id, &execution_id, "5:groupa");
    let child_id = SessionId::new(format!("fanout-{}", key.0)).unwrap();
    let wave = LocalFanoutWave {
        execution: execution_id.clone(),
        group: "group".into(),
        entry: StepId::new("n").unwrap(),
        join: StepId::new("join").unwrap(),
        input: json!({"items":["value"]}),
        context: None,
        failure_policy: None,
        concurrency: 1,
        branches: vec![LocalFanoutBranch {
            index: 0,
            item: json!("value"),
            reservation: NestedReservation {
                key: key.clone(),
                parent_session_id: parent.session_id.clone(),
                source_step_execution_id: execution_id,
                branch_id: "5:groupa".into(),
                kind: NestedInvocationKind::Fanout,
                child_session_id: child_id.clone(),
                metadata: json!({"groupId":"group","index":0}),
            },
        }],
    };
    let parent_claim = ClaimedStore::bind(&store, &staged, "owner", "parent-generation").unwrap();
    assert!(!parent_claim.is_local_fanout_child(&staged).unwrap());
    parent_claim.pin_local_fanout(&staged, &wave).unwrap();
    let initial = snapshot(child_id.clone(), Some(parent.session_id.clone()));
    parent_claim
        .admit_local_fanout_child(&staged, &wave, &key, &initial, "child-generation")
        .unwrap();
    assert_eq!(
        store
            .load_claimed_local_child(&parent.session_id, "owner", "parent-generation", &child_id)
            .unwrap(),
        initial
    );
    assert!(
        store
            .load_claimed_local_child(&parent.session_id, "owner", "stale-generation", &child_id)
            .is_err()
    );
    assert!(
        store
            .load_claimed_local_child(
                &parent.session_id,
                "other-owner",
                "parent-generation",
                &child_id
            )
            .is_err()
    );
    assert!(
        store
            .load_claimed_local_child(
                &parent.session_id,
                "owner",
                "parent-generation",
                &SessionId::new("foreign-child").unwrap()
            )
            .is_err()
    );
    let child_claim = ClaimedStore::bind(&store, &initial, "owner", "child-generation").unwrap();
    assert!(child_claim.is_local_fanout_child(&initial).unwrap());
    assert!(child_claim.is_local_fanout_child(&staged).is_err());
    let driver = Synthetic(AtomicUsize::new(0));
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo","nodes":[{"id":"n","kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential_claimed_fresh(
            request,
            &validation,
            initial,
            &runtime,
            &store,
            &child_claim,
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(driver.0.load(Ordering::SeqCst), 1);
    drop(child_claim);
    drop(parent_claim);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(reopened.load(&child_id).unwrap(), result);
}
