//! Handover settlement, linked replacement and resume behaviour.
use super::*;
use crate::{attempt::TeardownResult, stall::replacement::HandoverEvidence};
use std::sync::Mutex;

const CANONICAL: &str = "stall_recovery:handover:restart=1:nudges=2; attempt stalled after 2 nudges; triggering handover restart";

#[derive(Default)]
struct Scripted {
    stall_first: bool,
    proof: bool,
    next: Option<&'static str>,
    /// Execution identity and linkage observed at each dispatch.
    seen: Mutex<Vec<(ExecutionId, Value)>>,
}
impl Scripted {
    fn seen(&self) -> Vec<(ExecutionId, Value)> {
        self.seen.lock().unwrap().clone()
    }
}
impl StepExecutionDriver for Scripted {
    fn requires_teardown_proof(&self) -> bool {
        self.proof
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        let current = snapshot
            .executions
            .iter()
            .find(|item| &item.execution_id == execution_id)
            .unwrap();
        let mut seen = self.seen.lock().unwrap();
        let stall = self.stall_first && seen.is_empty();
        seen.push((
            execution_id.clone(),
            current.input_snapshot["stallRecovery"].clone(),
        ));
        Box::pin(async move {
            if stall {
                return Err(StepFailure {
                    kind: FailureKind::Stalled,
                    message: "attempt stalled".into(),
                    rerun_restart: Some(StallReplacement::Handover {
                        restart_index: 1,
                        nudges: 2,
                        evidence: Box::new(HandoverEvidence {
                            recent_events: vec![json!({"kind": "tool_call"})],
                            streamed_text: "partial [REDACTED]".into(),
                        }),
                    }),
                    teardown: Some(TeardownResult::Verified),
                });
            }
            Ok(StagedStepOutput {
                accepted_output: json!({"ok": true}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(self
            .next
            .filter(|next| step.step.id.as_str() != *next)
            .map(|next| StepId::new(next).unwrap()))
    }
}

async fn run(
    store: &dyn SessionStore,
    driver: &dyn StepExecutionDriver,
    request: PreflightRequest<'_>,
    session: &SessionId,
) -> Result<SessionSnapshot, SequentialRunError> {
    let runtime = SequentialRun {
        store,
        clock: Arc::new(FakeClock::new(chrono::Utc::now())),
        driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    WorkflowRunner::default()
        .run_sequential(request, &context, session.clone(), &runtime)
        .await
}

fn two_steps(payloads: &NodePayloads, resume: bool) -> PreflightRequest<'_> {
    let mut result = request(payloads, resume, Some(1));
    result.definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo",
            "nodes":[{"id":"n", "kind":"agent"}],
            "steps":[{"id":"first", "nodeId":"n"}, {"id":"second", "nodeId":"n"}]
        }))
        .unwrap(),
    )
    .unwrap();
    result
}

/// Leave a settled handover as the durable tail, as a crash before replacement would.
async fn settled_handover(store: &dyn SessionStore, request: PreflightRequest<'_>, id: &SessionId) {
    let interrupted = Driver {
        dispatches: AtomicUsize::new(0),
        fail_publish: AtomicBool::new(true),
    };
    assert!(matches!(
        run(store, &interrupted, request, id).await,
        Err(SequentialRunError::Publication(_))
    ));
    let mut snapshot = store.load(id).unwrap();
    let execution = &mut snapshot.executions[0];
    execution.status = ExecutionStatus::Failed;
    execution.failure_kind = Some(FailureKind::Stalled);
    execution.failure_reason = Some(CANONICAL.into());
    execution.accepted_output = None;
    execution.output_digest = None;
    execution.metadata = json!({});
    store.save(&snapshot).unwrap();
}

/// Record the linked replacement row, as a crash before acceptance would.
fn add_replacement_row(store: &dyn SessionStore, id: &SessionId, linked: bool) -> ExecutionId {
    let mut snapshot = store.load(id).unwrap();
    let mut orphan = snapshot.executions[0].clone();
    orphan.execution_id = ExecutionId::new("replacement").unwrap();
    orphan.status = ExecutionStatus::Running;
    orphan.failure_kind = None;
    orphan.failure_reason = None;
    orphan.completed_at = None;
    orphan.input_snapshot = if linked {
        json!({"stallRecovery": {
            "action": "handover",
            "restartIndex": 1,
            "previousExecutionId": snapshot.executions[0].execution_id.as_str(),
        }})
    } else {
        Value::Null
    };
    let execution_id = orphan.execution_id.clone();
    snapshot.executions.push(orphan);
    store.save(&snapshot).unwrap();
    execution_id
}

fn linkage(previous: &StepExecution) -> Value {
    json!({
        "action": "handover",
        "restartIndex": 1,
        "previousExecutionId": previous.execution_id.as_str(),
    })
}

#[tokio::test]
async fn in_process_handover_settles_with_evidence_and_links_replacement() {
    let store = MemStore::new();
    let driver = Scripted {
        stall_first: true,
        ..Default::default()
    };
    let payloads = NodePayloads::new();
    let session = SessionId::new("handover").unwrap();
    let done = run(
        &store,
        &driver,
        request(&payloads, false, Some(1)),
        &session,
    )
    .await
    .unwrap();
    assert_eq!(done.status, SessionStatus::Completed);
    assert_eq!(done.executions.len(), 2);
    let previous = &done.executions[0];
    assert_eq!(previous.status, ExecutionStatus::Failed);
    assert_eq!(previous.failure_kind, Some(FailureKind::Stalled));
    assert_eq!(previous.failure_reason.as_deref(), Some(CANONICAL));
    assert_eq!(
        previous.recent_backend_events(),
        Some(json!([{"kind": "tool_call"}]))
    );
    assert_eq!(
        previous.streamed_response_text().as_deref(),
        Some("partial [REDACTED]")
    );
    assert_eq!(
        done.executions[1].input_snapshot["stallRecovery"],
        linkage(previous)
    );
    assert_eq!(driver.seen()[1].1, linkage(previous));
}

#[tokio::test]
async fn pending_handover_resumes_with_a_linked_replacement() {
    let store = MemStore::new();
    let payloads = NodePayloads::new();
    let session = SessionId::new("pending-handover").unwrap();
    settled_handover(&store, request(&payloads, false, Some(1)), &session).await;
    let driver = Scripted::default();
    let done = run(&store, &driver, request(&payloads, true, Some(1)), &session)
        .await
        .unwrap();
    assert_eq!(done.status, SessionStatus::Completed);
    assert_eq!(done.executions.len(), 2);
    assert_eq!(done.executions[1].status, ExecutionStatus::Completed);
    assert_eq!(driver.seen().len(), 1);
    assert_eq!(driver.seen()[0].1, linkage(&done.executions[0]));
}

#[tokio::test]
async fn resumed_replacement_keeps_the_predecessor_step_charge() {
    let store = MemStore::new();
    let payloads = NodePayloads::new();
    let session = SessionId::new("charge").unwrap();
    settled_handover(&store, two_steps(&payloads, false), &session).await;
    let driver = Scripted {
        next: Some("second"),
        ..Default::default()
    };
    let done = run(&store, &driver, two_steps(&payloads, true), &session)
        .await
        .unwrap();
    assert_eq!(done.failure_kind, Some(FailureKind::MaxStepsExceeded));
    assert_eq!(driver.seen().len(), 1);
    assert_eq!(done.executions.len(), 2);
}

#[tokio::test]
async fn handover_orphan_resume_redispatches_the_same_execution() {
    let store = MemStore::new();
    let payloads = NodePayloads::new();
    let session = SessionId::new("orphan").unwrap();
    settled_handover(&store, request(&payloads, false, Some(1)), &session).await;
    let orphan = add_replacement_row(&store, &session, true);
    let driver = Scripted::default();
    let done = run(&store, &driver, request(&payloads, true, Some(1)), &session)
        .await
        .unwrap();
    assert_eq!(done.status, SessionStatus::Completed);
    assert_eq!(done.executions.len(), 2);
    assert_eq!(done.executions[1].execution_id, orphan);
    assert_eq!(driver.seen(), vec![(orphan, linkage(&done.executions[0]))]);
}

#[tokio::test]
async fn ordinary_orphan_remains_ambiguous() {
    let store = MemStore::new();
    let payloads = NodePayloads::new();
    let session = SessionId::new("ordinary-orphan").unwrap();
    settled_handover(&store, request(&payloads, false, Some(2)), &session).await;
    add_replacement_row(&store, &session, false);
    let driver = Scripted::default();
    assert!(matches!(
        run(&store, &driver, request(&payloads, true, Some(2)), &session).await,
        Err(SequentialRunError::AmbiguousAttempt)
    ));
    assert!(driver.seen().is_empty());
}

#[tokio::test]
async fn unsettled_attempt_proof_keeps_a_handover_orphan_closed() {
    let store = ProofTestStore::default();
    let payloads = NodePayloads::new();
    let session = SessionId::new("fenced-orphan").unwrap();
    settled_handover(&store, request(&payloads, false, Some(1)), &session).await;
    let orphan = add_replacement_row(&store, &session, true);
    store.reserve_attempt_proof(&session, &orphan).unwrap();
    let driver = Scripted {
        proof: true,
        ..Default::default()
    };
    assert!(matches!(
        run(&store, &driver, request(&payloads, true, Some(1)), &session).await,
        Err(SequentialRunError::Store(StoreError::InvocationConflict))
    ));
    assert!(driver.seen().is_empty());
    assert_eq!(
        store.load(&session).unwrap().executions[1].status,
        ExecutionStatus::Running
    );
}
