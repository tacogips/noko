//! Workflow watchdog forwarding through the combined native and base routes.
use super::*;
use noko_clock::SystemClock;
use noko_workflow::model::{StallStrategy, policy::ResolvedStallPolicy};
use serde_json::json;
use std::sync::atomic::{AtomicUsize, Ordering};

#[derive(Default)]
struct Base(AtomicUsize);

impl StepExecutionDriver for Base {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!("a watchdog policy must not take the unmonitored route")
    }
    fn execute_with_stall_policy<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
        _: Option<&'a dyn MonitoredOutput>,
        _: &'a ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(StepFailure::from("base watchdog".to_owned())) })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}

struct Unused;
impl noko_runner::dispatch::BackendEventReceipt for Unused {
    fn persist<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'a, ()> {
        unreachable!()
    }
}
impl MonitoredOutput for Unused {
    fn validate_and_stage(&self, _: &ValidatedStep, _: Value) -> Result<StagedStepOutput, String> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}

fn step(node: &str) -> ValidatedStep {
    ValidatedStep {
        step: serde_json::from_value(json!({"id": node, "nodeId": node})).unwrap(),
        plugin_target: None,
        agent_model: None,
    }
}

#[tokio::test]
async fn watchdog_policy_reaches_the_route_that_owns_the_node() {
    let base = Arc::new(Base::default());
    let routes = NativeMonitoredRoutes {
        nodes: [NodeId::new("native").unwrap()].into(),
        base: base.clone(),
        native: MonitoredDriver {
            nodes: Default::default(),
            clock: Arc::new(SystemClock),
            receipt: Arc::new(Unused),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Unused),
        },
    };
    let now = noko_clock::Clock::now(&SystemClock);
    let id = noko_session::SessionId::new("stall").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("stall").unwrap(),
        status: noko_session::SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let policy = ResolvedStallPolicy {
        enabled: true,
        check_interval_seconds: 1,
        stall_threshold_seconds: 1,
        nudge_grace_seconds: 1,
        strategy: StallStrategy::Rerun,
        nudge_prompt: String::new(),
        max_nudges: 0,
        max_handover_restarts: 0,
        handover_prompt_template: String::new(),
    };
    let execution = ExecutionId::new("attempt").unwrap();
    let run = |node: &str| {
        let step = step(node);
        let (routes, snapshot, execution, policy) = (&routes, &snapshot, &execution, &policy);
        async move {
            routes
                .execute_with_stall_policy(
                    &step,
                    snapshot,
                    execution,
                    CancellationToken::new(),
                    None,
                    policy,
                )
                .await
                .err()
                .expect("neither synthetic route succeeds")
                .message
        }
    };
    assert_eq!(run("ordinary").await, "base watchdog");
    assert_eq!(base.0.load(Ordering::SeqCst), 1);
    // The native driver answers for its own node instead of the fail-closed default.
    let native = run("native").await;
    assert!(
        native != "base watchdog" && !native.contains("cannot bind workflow watchdog"),
        "{native}"
    );
    assert_eq!(base.0.load(Ordering::SeqCst), 1);
}
