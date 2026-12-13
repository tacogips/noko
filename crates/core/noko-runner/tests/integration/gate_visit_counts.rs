//! Gate visits recorded by the runner are read back by the observer digest.
use chrono::Utc;
use noko_clock::FakeClock;
use noko_observe::summarize_snapshot;
use noko_runner::{
    attempt::TeardownResult,
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
    stall::replacement::StallReplacement,
};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, MemStore, SessionId, SessionSnapshot, SessionStatus,
    StepExecution,
};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    future::Future,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

/// Visits the gate twice, replacing one stalled gate attempt along the way.
#[derive(Default)]
struct Driver {
    review_dispatches: AtomicUsize,
    review_publications: AtomicUsize,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        let stall = step.step.id.as_str() == "review"
            && self.review_dispatches.fetch_add(1, Ordering::SeqCst) == 0;
        Box::pin(async move {
            if stall {
                return Err(StepFailure {
                    kind: FailureKind::Stalled,
                    message: "attempt stalled".into(),
                    rerun_restart: Some(StallReplacement::Rerun { restart_index: 1 }),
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
        let next = if step.step.id.as_str() == "work" {
            Some("review")
        } else if self.review_publications.fetch_add(1, Ordering::SeqCst) == 0 {
            Some("work")
        } else {
            None
        };
        Ok(next.map(|id| StepId::new(id).unwrap()))
    }
}

#[tokio::test]
async fn runner_gate_executions_are_counted_without_replaced_attempts() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"gated",
            "nodes":[{"id":"n", "kind":"agent"}],
            "steps":[{"id":"work", "nodeId":"n"}, {"id":"review", "nodeId":"n"}],
            "loop":{"gates":[{"id":"review-gate", "stepId":"review"}]}
        }))
        .unwrap(),
    )
    .unwrap();
    let store = MemStore::new();
    let driver = Driver::default();
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(FakeClock::new(Utc::now())),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(10),
        max_loop_iterations: 3,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let done = WorkflowRunner::default()
        .run_sequential_published(
            request,
            &validation,
            SessionId::new("gates").unwrap(),
            &runtime,
            &store,
        )
        .await
        .unwrap();
    assert_eq!(done.status, SessionStatus::Completed);
    for execution in &done.executions {
        let gate = execution.metadata.get("gateId").and_then(|id| id.as_str());
        let expected = (execution.step_id.as_str() == "review").then_some("review-gate");
        assert_eq!(gate, expected);
    }
    assert_eq!(
        done.executions
            .iter()
            .filter(|execution| execution.status == ExecutionStatus::Failed)
            .count(),
        1
    );
    assert_eq!(
        summarize_snapshot(&done, Utc::now()).gate_visit_counts,
        BTreeMap::from([("review-gate".to_owned(), 2)])
    );
}
