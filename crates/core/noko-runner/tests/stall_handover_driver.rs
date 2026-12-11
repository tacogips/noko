//! Stall handover through `MonitoredDriver`, in process and on resume.
use chrono::Utc;
use noko_clock::{Clock, FakeClock};
use noko_redact::Redactor;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
    },
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{SequentialRun, SequentialRunError, StagedStepOutput},
    },
    stall::handover::{HandoverEnvironment, WorkspaceSummaryProvider},
};
use noko_session::{
    AdapterError, AdapterFuture, BackendSessionId, ExecutionId, ExecutionStatus, FailureKind,
    FollowUpSender, MemStore, NodeOutcome, NodePayload, SessionId, SessionSnapshot, SessionStatus,
    SessionStore, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_workflow::{
    model::{
        NodeId, StepId, WorkflowDefinition,
        policy::{ResolvedStallPolicy, resolve_stall_recovery},
    },
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

const SECRET: &str = "hunter2-secret";
const PROMPT: &str = "Original objective: ship the widget";

struct Summary {
    entered: Arc<Notify>,
    hang: bool,
}
impl WorkspaceSummaryProvider for Summary {
    fn summarize<'a>(
        &'a self,
        environment: &'a BTreeMap<String, String>,
        _: &'a dyn Clock,
        _: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Option<String>> + Send + 'a>> {
        Box::pin(async move {
            self.entered.notify_one();
            if self.hang {
                std::future::pending::<()>().await;
            }
            Some(format!(
                "M src/widget.rs ({}) {SECRET}",
                environment.get("MARKER").map_or("", String::as_str)
            ))
        })
    }
}

/// Stalls on its first dispatch when asked to, then succeeds.
struct Agent {
    stall_first: bool,
    inputs: Mutex<Vec<Value>>,
    emitted: Notify,
    summary: Arc<Summary>,
}
impl Agent {
    fn new(stall_first: bool, hang_summary: bool) -> Arc<Self> {
        Arc::new(Self {
            stall_first,
            inputs: Mutex::new(Vec::new()),
            emitted: Notify::new(),
            summary: Arc::new(Summary {
                entered: Arc::new(Notify::new()),
                hang: hang_summary,
            }),
        })
    }
    fn inputs(&self) -> Vec<Value> {
        self.inputs.lock().unwrap().clone()
    }
}
impl MonitoredNodeAdapter for Agent {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        let stall = {
            let mut inputs = self.inputs.lock().unwrap();
            inputs.push(payload.input.clone());
            self.stall_first && inputs.len() == 1
        };
        Box::pin(async move {
            if !stall {
                return Ok(NodeOutcome {
                    output: json!({"ok": true}),
                });
            }
            for delta in ["editing widget with hunter2-", "secret now"] {
                ctx.events
                    .on_event(ObservedBackendEvent {
                        kind: "agent_message_chunk".into(),
                        is_heartbeat: false,
                        backend_session_id: Some(BackendSessionId::new("backend-1").unwrap()),
                        streamed_text_delta: Some(delta.into()),
                        payload: json!({"text": format!("token is {SECRET}")}),
                        observed_at: Utc::now(),
                    })
                    .await?;
            }
            self.emitted.notify_one();
            ctx.cancel.cancelled().await;
            Err(AdapterError("cancelled".into()))
        })
    }
    fn handover_environment(&self) -> HandoverEnvironment {
        let mut redactor = Redactor::new();
        redactor.register_secret(SECRET);
        HandoverEnvironment {
            redactor,
            environment: BTreeMap::from([("MARKER".into(), "from-env".into())]),
            workspace_summary: Some(self.summary.clone()),
        }
    }
}

#[derive(Default)]
struct Sender(Notify);
impl FollowUpSender for Sender {
    fn send_follow_up<'a>(
        &'a self,
        _: &'a BackendSessionId,
        _: &'a str,
        _: CancellationToken,
    ) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0.notify_one();
            Ok(())
        })
    }
}

struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

struct Output;
impl MonitoredOutput for Output {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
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

fn policy() -> ResolvedStallPolicy {
    let mut policy = resolve_stall_recovery(None, None, None, None);
    policy.enabled = true;
    policy.check_interval_seconds = 5;
    policy.stall_threshold_seconds = 5;
    policy.nudge_grace_seconds = 5;
    policy.max_nudges = 1;
    policy
}

struct Harness {
    store: MemStore,
    clock: Arc<FakeClock>,
    sender: Arc<Sender>,
    driver: MonitoredDriver,
    cancel: CancellationToken,
}
impl Harness {
    fn new(agent: Arc<Agent>, input: Value, stall: ResolvedStallPolicy) -> Self {
        let clock = Arc::new(FakeClock::new(Utc::now()));
        let sender = Arc::new(Sender::default());
        let config = MonitoredConfig {
            kind: MonitoredKind::Agent {
                adapter: agent,
                force_read_only: false,
            },
            payload: NodePayload {
                input,
                tool_policy: ToolPolicy {
                    preset: ToolPolicyPreset::Default,
                },
            },
            stall,
            deadline: None,
            teardown_timeout: Duration::from_secs(1),
        };
        let driver = MonitoredDriver {
            nodes: BTreeMap::from([(NodeId::new("n").unwrap(), config)]),
            clock: clock.clone(),
            receipt: Arc::new(Receipt),
            observer: None,
            follow_up: Some(sender.clone()),
            workspace_probe: None,
            output: Arc::new(Output),
        };
        Self {
            store: MemStore::new(),
            clock,
            sender,
            driver,
            cancel: CancellationToken::new(),
        }
    }

    async fn run(&self, resume: bool) -> Result<SessionSnapshot, SequentialRunError> {
        let runtime = SequentialRun {
            store: &self.store,
            clock: self.clock.clone(),
            driver: &self.driver,
            observers: &[],
            cancel: self.cancel.clone(),
            default_step_timeout_ms: None,
        };
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let validation = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let request = PreflightRequest {
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                    .unwrap(),
            )
            .unwrap(),
            payloads: &payloads,
            fresh: !resume,
            resume,
            rerun: false,
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        WorkflowRunner::default()
            .run_sequential(request, &validation, session(), &runtime)
            .await
    }

    /// Persist an interrupted session: a settled handover and optionally its replacement row.
    fn seed(&self, replacement_restart_index: Option<u32>) {
        let now = self.clock.now();
        let mut previous = execution("previous", ExecutionStatus::Failed);
        previous.failure_kind = Some(FailureKind::Stalled);
        previous.failure_reason = Some("stall_recovery:handover:restart=1:nudges=2".into());
        previous.set_recent_backend_events(json!([{"kind": "tool_call"}]));
        previous.set_streamed_response_text("half finished".into());
        let mut executions = vec![previous];
        if let Some(restart_index) = replacement_restart_index {
            let mut replacement = execution("replacement", ExecutionStatus::Running);
            replacement.input_snapshot = json!({"stallRecovery": {
                "action": "handover",
                "restartIndex": restart_index,
                "previousExecutionId": "previous",
            }});
            executions.push(replacement);
        }
        self.store
            .save(&SessionSnapshot {
                session_id: session(),
                root_session_id: session(),
                parent_session_id: None,
                workflow_id: serde_json::from_value(json!("demo")).unwrap(),
                status: SessionStatus::Running,
                failure_kind: None,
                current_step_id: Some(StepId::new("n").unwrap()),
                created_at: now,
                updated_at: now,
                executions,
                messages: Vec::new(),
                variables: json!({}),
                recovery_lineage: None,
                metadata: json!({}),
            })
            .unwrap();
    }
}

fn session() -> SessionId {
    SessionId::new("handover").unwrap()
}

fn execution(id: &str, status: ExecutionStatus) -> StepExecution {
    StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new("n").unwrap(),
        node_id: NodeId::new("n").unwrap(),
        attempt: 1,
        status,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: Value::Null,
        accepted_output: None,
        output_digest: None,
        started_at: Utc::now(),
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: json!({}),
    }
}

async fn bounded<T>(future: impl Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(30), future)
        .await
        .expect("test did not finish")
}

#[tokio::test]
async fn unanswered_nudge_hands_over_to_a_new_session_with_redacted_context() {
    let agent = Agent::new(true, false);
    let harness = Harness::new(agent.clone(), json!({"prompt": PROMPT}), policy());
    let controller = async {
        agent.emitted.notified().await;
        harness.clock.advance(Duration::from_secs(5));
        harness.sender.0.notified().await;
        harness.clock.advance(Duration::from_secs(5));
        std::future::pending::<()>().await;
    };
    let done = bounded(async {
        tokio::select! {
            result = harness.run(false) => result,
            () = controller => unreachable!("controller never completes"),
        }
    })
    .await
    .unwrap();

    assert_eq!(done.status, SessionStatus::Completed);
    assert_eq!(done.executions.len(), 2);
    let previous = &done.executions[0];
    assert_eq!(previous.failure_kind, Some(FailureKind::Stalled));
    assert_eq!(
        previous.failure_reason.as_deref(),
        Some(
            "stall_recovery:handover:restart=1:nudges=1; attempt stalled after 1 nudges; triggering handover restart"
        )
    );
    assert_eq!(
        previous.streamed_response_text().as_deref(),
        Some("editing widget with [REDACTED] now")
    );
    let events = previous.recent_backend_events().unwrap();
    assert_eq!(events.as_array().map(Vec::len), Some(2));
    assert_eq!(events[0]["kind"], "agent_message_chunk");
    assert!(events[0]["observedAt"].is_string());
    assert_eq!(
        done.executions[1].input_snapshot["stallRecovery"],
        json!({
            "action": "handover",
            "restartIndex": 1,
            "previousExecutionId": previous.execution_id.as_str(),
        })
    );
    assert!(!serde_json::to_string(&done).unwrap().contains(SECRET));

    let inputs = agent.inputs();
    assert_eq!(inputs.len(), 2);
    // Agent payloads also carry the dispatching step input (`stepInput`).
    assert_eq!(inputs[0]["prompt"], json!(PROMPT));
    assert!(inputs[0].get("stepInput").is_some());
    assert_eq!(inputs[1]["sessionPolicy"], json!({"mode": "new"}));
    let prompt = inputs[1]["prompt"].as_str().unwrap();
    for expected in [
        PROMPT,
        "Nudges: 1",
        "Restart: 1",
        previous.execution_id.as_str(),
        "agent_message_chunk",
        "editing widget with [REDACTED] now",
        "M src/widget.rs (from-env) [REDACTED]",
    ] {
        assert!(prompt.contains(expected), "missing {expected}");
    }
    assert!(!prompt.contains(SECRET));
}

#[tokio::test]
async fn pending_and_orphaned_handovers_share_the_prompt_path_on_resume() {
    for replacement in [None, Some(1)] {
        let agent = Agent::new(false, false);
        let mut stall = policy();
        // A blank template selects the built-in one.
        stall.handover_prompt_template = String::new();
        let harness = Harness::new(agent.clone(), json!({"prompt": PROMPT}), stall);
        harness.seed(replacement);
        let done = bounded(harness.run(true)).await.unwrap();
        assert_eq!(done.status, SessionStatus::Completed);
        assert_eq!(done.executions.len(), 2);
        let inputs = agent.inputs();
        assert_eq!(inputs.len(), 1);
        assert_eq!(inputs[0]["sessionPolicy"], json!({"mode": "new"}));
        let prompt = inputs[0]["prompt"].as_str().unwrap();
        for expected in [
            PROMPT,
            "Nudges: 2",
            "Previous execution: previous",
            "tool_call",
            "half finished",
        ] {
            assert!(prompt.contains(expected), "missing {expected}");
        }
    }
}

#[tokio::test]
async fn unbuildable_handover_is_never_dispatched() {
    let mut bad_template = policy();
    bad_template.handover_prompt_template = "{{unknown}}".into();
    for (input, stall, replacement) in [
        (Value::Null, policy(), None),
        (json!({"prompt": ["not", "text"]}), policy(), None),
        (json!({"prompt": PROMPT}), policy(), Some(7)),
        (json!({"prompt": PROMPT}), bad_template, None),
    ] {
        let agent = Agent::new(false, false);
        let harness = Harness::new(agent.clone(), input, stall);
        harness.seed(replacement);
        let Err(SequentialRunError::Step(failure)) = bounded(harness.run(true)).await else {
            panic!("handover must fail closed");
        };
        assert_eq!(failure.kind, FailureKind::PolicyBlocked);
        assert_eq!(
            failure.teardown,
            Some(noko_runner::attempt::TeardownResult::NotRequired)
        );
        assert!(agent.inputs().is_empty());
    }
}

#[tokio::test]
async fn cancellation_interrupts_a_pending_workspace_summary_without_dispatch() {
    let agent = Agent::new(false, true);
    let harness = Harness::new(agent.clone(), json!({"prompt": PROMPT}), policy());
    harness.seed(None);
    let (done, ()) = bounded(async {
        tokio::join!(harness.run(true), async {
            agent.summary.entered.notified().await;
            harness.cancel.cancel();
        })
    })
    .await;
    assert_eq!(done.unwrap().status, SessionStatus::Cancelled);
    assert!(agent.inputs().is_empty());
}
