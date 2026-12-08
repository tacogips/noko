//! Agent and standard I/O execution through monitored supervision.
//! `MonitoredDriver` is a concrete leaf; external callee resolution is injected at
//! the `DispatchDriver` layer above monitoring.

mod handover;

use chrono::{DateTime, Utc};
use noko_clock::Clock;
use noko_loop::{Policies, policy::StepPolicyInput};
use noko_session::{
    ExecutionId, FailureKind, FollowUpSender, NodePayload, SessionEnvelope, SessionSnapshot,
    StepEnvelope, StepExecution,
};
use noko_workflow::{
    model::{
        NodeId, StepId,
        policy::{
            ResolvedStallPolicy, StallRecoveryPolicy, validate_resolved_stall_policy,
            validate_stall_policy_fields,
        },
    },
    validate::ValidatedStep,
};
use serde_json::Value;
use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

use crate::{
    dispatch::{
        AttemptExecutionContext, BackendEventObserver, BackendEventReceipt, LegacyTeardownPolicy,
        MonitoredNodeAdapter, MonitoredStdioExecutor, ReceiptedAttemptEventSink,
        agent::{AgentAttempt, execute_agent},
        stdio::{StdioAttempt, execute_stdio},
    },
    runner::execution::{
        PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
    },
    stall::{
        handover::HandoverEnvironment,
        progress::{ProgressTracker, WorkspaceFingerprintProbe},
        replacement::{CapturingEventSink, EvidenceCapture, StallReplacement},
        watchdog::{Watchdog, WatchdogOutcome},
    },
    supervisor::RaceOutcome,
};

/// A configured supported node executor; callers must derive configuration from preflight.
pub enum MonitoredKind {
    Agent {
        adapter: Arc<dyn MonitoredNodeAdapter>,
        force_read_only: bool,
    },
    Stdio {
        executor: Arc<dyn MonitoredStdioExecutor>,
        policies: Policies,
        policy_input: StepPolicyInput,
    },
}

/// Per-node execution settings and resolved watchdog policy.
pub struct MonitoredConfig {
    pub kind: MonitoredKind,
    pub payload: NodePayload,
    pub stall: ResolvedStallPolicy,
    pub deadline: Option<DateTime<Utc>>,
    pub teardown_timeout: Duration,
}

/// Host validation and idempotent route publication boundary.
pub trait MonitoredOutput: Send + Sync {
    fn validate_and_stage(
        &self,
        step: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String>;
    /// Use the same publisher when DispatchDriver delegates monitored execution.
    fn requires_shared_staging(&self) -> bool {
        false
    }

    /// Allow a policy to validate output against trusted session input.
    fn validate_in_session(
        &self,
        step: &ValidatedStep,
        _snapshot: &SessionSnapshot,
        output: Value,
    ) -> Result<StagedStepOutput, StepFailure> {
        self.validate_and_stage(step, output)
            .map_err(StepFailure::from)
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String>;

    /// Return the trusted selected route, replaying its committed receipt if present.
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.publish(step, snapshot, execution)
            .map(|next_step_id| PublishedStepRoute {
                next_step_id,
                transition_label: None,
            })
    }

    /// Return the selected route and optional transaction-local output delivery.
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.publish_route(step, snapshot, execution)
            .map(|route| StepPublication {
                route,
                deliver_accepted_output: false,
                accepted_review: None,
                fanout: None,
            })
    }
}

/// Driver for explicitly configured monitored Agent and Stdio steps.
pub struct MonitoredDriver {
    pub nodes: BTreeMap<NodeId, MonitoredConfig>,
    pub clock: Arc<dyn Clock>,
    pub receipt: Arc<dyn BackendEventReceipt>,
    pub observer: Option<Arc<dyn BackendEventObserver>>,
    pub follow_up: Option<Arc<dyn FollowUpSender>>,
    pub workspace_probe: Option<Arc<dyn WorkspaceFingerprintProbe>>,
    pub output: Arc<dyn MonitoredOutput>,
}

/// Concrete monitored driver with prevalidated, step-specific watchdog policies.
/// Bindings are checked against the actual driver before it is erased behind a trait.
pub struct StepPolicyMonitoredDriver {
    driver: MonitoredDriver,
    bindings: BTreeMap<StepId, (NodeId, ResolvedStallPolicy)>,
}

impl MonitoredDriver {
    /// Bind each step to a configured concrete node and its effective watchdog policy.
    pub fn with_step_policies(
        self,
        bindings: BTreeMap<StepId, (NodeId, ResolvedStallPolicy)>,
    ) -> Result<StepPolicyMonitoredDriver, String> {
        for (node, policy) in bindings.values() {
            if !self.nodes.contains_key(node) {
                return Err("monitored node is not configured".into());
            }
            let fields = StallRecoveryPolicy {
                enabled: Some(policy.enabled),
                check_interval_seconds: Some(policy.check_interval_seconds),
                stall_threshold_seconds: Some(policy.stall_threshold_seconds),
                nudge_grace_seconds: Some(policy.nudge_grace_seconds),
                strategy: Some(policy.strategy),
                nudge_prompt: Some(policy.nudge_prompt.clone()),
                max_nudges: Some(policy.max_nudges),
                max_handover_restarts: Some(policy.max_handover_restarts),
                handover_prompt_template: Some(policy.handover_prompt_template.clone()),
            };
            validate_stall_policy_fields(&fields).map_err(|error| error.to_string())?;
            validate_resolved_stall_policy(policy).map_err(|error| error.to_string())?;
        }
        Ok(StepPolicyMonitoredDriver {
            driver: self,
            bindings,
        })
    }

    fn execute_using_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        publication: &'a dyn MonitoredOutput,
        policy: Option<&'a ResolvedStallPolicy>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.execute_monitored(step, snapshot, execution_id, cancel, publication, policy)
                .await
        })
    }
}

impl StepPolicyMonitoredDriver {
    /// Read the bindings attached to this concrete driver.
    #[must_use]
    pub fn bindings(&self) -> &BTreeMap<StepId, (NodeId, ResolvedStallPolicy)> {
        &self.bindings
    }
}

impl StepExecutionDriver for MonitoredDriver {
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        self.nodes.get(&step.step.node_id)?;
        noko_session::resolve_inbox(snapshot, &step.step.id).ok()
    }

    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.nodes.get(&step.step.node_id).is_some_and(|config| {
            let policy = match &config.kind {
                MonitoredKind::Agent { adapter, .. } => adapter.teardown_policy(),
                MonitoredKind::Stdio { executor, .. } => executor.teardown_policy(),
            };
            matches!(
                policy,
                LegacyTeardownPolicy::VerifiedBy(_) | LegacyTeardownPolicy::MonitoredVerifiedBy(_)
            )
        })
    }

    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_with_publication(step, snapshot, execution_id, cancel, self.output.as_ref())
    }

    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        publication: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_using_policy(step, snapshot, execution_id, cancel, publication, None)
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.output.publish(step, snapshot, execution)
    }

    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.output.publish_route(step, snapshot, execution)
    }

    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.output.publish_step(step, snapshot, execution)
    }
}

impl MonitoredDriver {
    fn execute_monitored<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        publication: &'a dyn MonitoredOutput,
        policy: Option<&'a ResolvedStallPolicy>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let config = self
                .nodes
                .get(&step.step.node_id)
                .ok_or_else(|| "monitored node is not configured".to_owned())?;
            let policy = policy.unwrap_or(&config.stall);
            let (environment, payload) = match &config.kind {
                MonitoredKind::Agent { adapter, .. } => {
                    let environment = adapter.handover_environment();
                    let payload = handover::attempt_payload(handover::PayloadRequest {
                        step,
                        snapshot,
                        execution_id,
                        payload: &config.payload,
                        template: &policy.handover_prompt_template,
                        environment: &environment,
                        clock: self.clock.as_ref(),
                        cancel: &cancel,
                        deadline: config.deadline,
                    })
                    .await?;
                    (environment, payload)
                }
                MonitoredKind::Stdio { .. } => {
                    (HandoverEnvironment::default(), config.payload.clone())
                }
            };
            let capture = policy
                .enabled
                .then(|| Arc::new(EvidenceCapture::new(environment.redactor)));
            let progress = Arc::new(ProgressTracker::new(self.clock.clone()));
            let events = Arc::new(CapturingEventSink {
                inner: ReceiptedAttemptEventSink {
                    progress: progress.clone(),
                    receipt: Arc::new(crate::dispatch::AttemptBoundReceipt::new(
                        self.receipt.clone(),
                        snapshot.session_id.clone(),
                        execution_id.clone(),
                    )),
                    observer: self.observer.clone(),
                },
                capture: capture.clone(),
            });
            let ctx = AttemptExecutionContext {
                session_envelope: SessionEnvelope {
                    session_id: snapshot.session_id.clone(),
                },
                step_envelope: StepEnvelope {
                    execution_id: execution_id.clone(),
                    step_id: step.step.id.clone(),
                },
                cancel: cancel.child_token(),
                teardown_timeout: config.teardown_timeout,
                events,
            };
            let claim = CancellationToken::new();
            let stop_watchdog = CancellationToken::new();
            let restart_count = u32::try_from(crate::stall::resume::reconstruct_charge(
                &snapshot.executions,
                &step.step.id,
            ))
            .unwrap_or(u32::MAX);
            let monitor = Watchdog {
                policy,
                clock: self.clock.clone(),
                progress,
                follow_up: self.follow_up.as_deref(),
                workspace_probe: self.workspace_probe.as_deref(),
                cancel: stop_watchdog.clone(),
                handover_restarts: restart_count,
            };
            let monitor_claim = claim.clone();
            let monitor_future = async move {
                let outcome = monitor.run().await;
                if matches!(
                    outcome,
                    WatchdogOutcome::Rerun
                        | WatchdogOutcome::HandoverRestart { .. }
                        | WatchdogOutcome::FailStalled
                ) {
                    monitor_claim.cancel();
                }
                outcome
            };
            let attempt_future = async {
                let result = match &config.kind {
                    MonitoredKind::Agent {
                        adapter,
                        force_read_only,
                    } => {
                        execute_agent(AgentAttempt {
                            adapter: adapter.clone(),
                            payload,
                            context: ctx,
                            clock: self.clock.clone(),
                            parent_cancel: cancel,
                            deadline: config.deadline,
                            watchdog_claim: claim,
                            teardown_timeout: config.teardown_timeout,
                            force_read_only: *force_read_only,
                        })
                        .await
                    }
                    MonitoredKind::Stdio {
                        executor,
                        policies,
                        policy_input,
                    } => execute_stdio(
                        policies,
                        policy_input,
                        StdioAttempt {
                            executor: executor.clone(),
                            payload,
                            context: ctx,
                            clock: self.clock.clone(),
                            parent_cancel: cancel,
                            deadline: config.deadline,
                            watchdog_claim: claim,
                            teardown_timeout: config.teardown_timeout,
                        },
                    )
                    .await
                    .map_err(|_| StepFailure {
                        kind: FailureKind::PolicyBlocked,
                        message: "standard I/O execution blocked by policy".into(),
                        rerun_restart: None,
                        // Policy is evaluated before the executor is spawned.
                        teardown: Some(crate::attempt::TeardownResult::Verified),
                    })?,
                };
                Ok::<_, StepFailure>(result)
            };
            let result_future = async {
                let result = attempt_future.await;
                stop_watchdog.cancel();
                result
            };
            let (result, watchdog_outcome) = tokio::join!(result_future, monitor_future);
            let result = result?;
            match result.outcome {
                RaceOutcome::NormalCompletion => {
                    let failure = |message: String| StepFailure {
                        teardown: Some(result.teardown),
                        ..StepFailure::from(message)
                    };
                    let output = result
                        .completion
                        .ok_or_else(|| failure("attempt completion missing".to_owned()))?
                        .map_err(|error| failure(error.to_string()))?
                        .map_err(|error| failure(error.to_string()))?
                        .output;
                    publication
                        .validate_in_session(step, snapshot, output)
                        .map_err(|mut error| {
                            // A successful adapter completion has no interrupted work to prove stopped.
                            error.teardown = Some(crate::attempt::TeardownResult::NotRequired);
                            error
                        })
                }
                RaceOutcome::ParentCancel => Err(StepFailure {
                    teardown: Some(result.teardown),
                    kind: FailureKind::Cancelled,
                    message: "attempt cancelled".into(),
                    rerun_restart: None,
                }),
                RaceOutcome::SupervisorDeadline => Err(StepFailure {
                    teardown: Some(result.teardown),
                    kind: FailureKind::NodeTimeout,
                    message: "attempt timed out".into(),
                    rerun_restart: None,
                }),
                RaceOutcome::WatchdogClaim => Err(StepFailure {
                    teardown: Some(result.teardown),
                    kind: FailureKind::Stalled,
                    message: "attempt stalled".into(),
                    // Only proved teardown may authorize a replacement.
                    rerun_restart: result
                        .replacement_allowed
                        .then(|| {
                            replacement(
                                watchdog_outcome,
                                restart_count.saturating_add(1),
                                capture.as_deref(),
                            )
                        })
                        .flatten(),
                }),
                RaceOutcome::Pending => Err(StepFailure::from(
                    "attempt returned without an outcome".to_owned(),
                )),
            }
        })
    }
}

fn replacement(
    outcome: WatchdogOutcome,
    restart_index: u32,
    capture: Option<&EvidenceCapture>,
) -> Option<StallReplacement> {
    match outcome {
        WatchdogOutcome::Rerun => Some(StallReplacement::Rerun { restart_index }),
        WatchdogOutcome::HandoverRestart { nudges } => Some(StallReplacement::Handover {
            restart_index,
            nudges,
            evidence: Box::new(capture.map(EvidenceCapture::finish).unwrap_or_default()),
        }),
        WatchdogOutcome::Disabled | WatchdogOutcome::Cancelled | WatchdogOutcome::FailStalled => {
            None
        }
    }
}

impl StepExecutionDriver for StepPolicyMonitoredDriver {
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        match self.bindings.get(&step.step.id) {
            Some((node, _)) if node == &step.step.node_id => {
                self.driver.history_input(step, snapshot)
            }
            _ => None,
        }
    }

    fn external_callees(
        &self,
    ) -> Option<&dyn crate::runner::fanout::external::ExternalCalleeResolver> {
        self.driver.external_callees()
    }

    fn max_fanout_concurrency(&self) -> usize {
        self.driver.max_fanout_concurrency()
    }

    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.driver.requires_step_teardown_proof(step)
    }

    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_with_publication(
            step,
            snapshot,
            execution_id,
            cancel,
            self.driver.output.as_ref(),
        )
    }

    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        publication: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        match self.bindings.get(&step.step.id) {
            Some((node, policy)) if node == &step.step.node_id => self.driver.execute_using_policy(
                step,
                snapshot,
                execution_id,
                cancel,
                publication,
                Some(policy),
            ),
            _ => Box::pin(async {
                Err(StepFailure::from(
                    "monitored step policy is not bound".to_owned(),
                ))
            }),
        }
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.driver.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.driver.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.driver.publish_step(step, snapshot, execution)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        dispatch::ObservedBackendEvent,
        preflight::PreflightRequest,
        runner::{WorkflowRunner, execution::SequentialRun},
    };
    use noko_clock::FakeClock;
    use noko_session::{
        AdapterError, AdapterFuture, MemStore, NodeOutcome, SessionId, ToolPolicy, ToolPolicyPreset,
    };
    use noko_workflow::{
        model::{WorkflowDefinition, policy::resolve_stall_recovery},
        validate::{NodePayloads, PluginCatalog, ValidationContext},
    };
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[derive(Default)]
    struct ProofStore {
        inner: MemStore,
        attempt: std::sync::Mutex<Option<ExecutionId>>,
    }
    impl noko_session::SessionStore for ProofStore {
        fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
            noko_session::ExecutionPersistence::Durable
        }
        fn load(&self, id: &SessionId) -> Result<SessionSnapshot, noko_session::StoreError> {
            self.inner.load(id)
        }
        fn save(&self, snapshot: &SessionSnapshot) -> Result<(), noko_session::StoreError> {
            self.inner.save(snapshot)
        }
        fn reserve_attempt_proof(
            &self,
            _: &SessionId,
            id: &ExecutionId,
        ) -> Result<(), noko_session::StoreError> {
            let mut attempt = self.attempt.lock().unwrap();
            if attempt.is_some() {
                return Err(noko_session::StoreError::InvocationConflict);
            }
            *attempt = Some(id.clone());
            Ok(())
        }
        fn settle_attempt_proof(
            &self,
            _: &SessionId,
            id: &ExecutionId,
        ) -> Result<(), noko_session::StoreError> {
            let mut attempt = self.attempt.lock().unwrap();
            if attempt.as_ref() != Some(id) {
                return Err(noko_session::StoreError::InvocationConflict);
            }
            *attempt = None;
            Ok(())
        }
    }
    struct Agent(AtomicUsize);
    impl MonitoredNodeAdapter for Agent {
        fn execute_monitored<'a>(
            &'a self,
            _: &'a NodePayload,
            _: &'a AttemptExecutionContext,
        ) -> AdapterFuture<'a, NodeOutcome> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {
                Ok(NodeOutcome {
                    output: json!({"ok": true}),
                })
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
            if output != json!({"ok": true}) {
                return Err("invalid output".into());
            }
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: Value::Null,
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
    #[tokio::test]
    async fn agent_executes_through_monitored_driver_and_publication() -> Result<(), AdapterError> {
        let agent = Arc::new(Agent(AtomicUsize::new(0)));
        let clock = Arc::new(FakeClock::new(Utc::now()));
        let id = NodeId::new("n").unwrap();
        let driver = MonitoredDriver {
            nodes: BTreeMap::from([(
                id,
                MonitoredConfig {
                    kind: MonitoredKind::Agent {
                        adapter: agent.clone(),
                        force_read_only: false,
                    },
                    payload: NodePayload {
                        input: Value::Null,
                        tool_policy: ToolPolicy {
                            preset: ToolPolicyPreset::Default,
                        },
                    },
                    stall: resolve_stall_recovery(None, None, None, None),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                },
            )]),
            clock: clock.clone(),
            receipt: Arc::new(Receipt),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Output),
        };
        let store = ProofStore::default();
        let runtime = SequentialRun {
            store: &store,
            clock,
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap();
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
            max_steps: None,
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let result = WorkflowRunner::default()
            .run_sequential(
                request,
                &validation,
                SessionId::new("agent").unwrap(),
                &runtime,
            )
            .await
            .unwrap();
        assert_eq!(result.status, noko_session::SessionStatus::Completed);
        assert_eq!(agent.0.load(Ordering::SeqCst), 1);
        assert!(store.attempt.lock().unwrap().is_none());
        Ok(())
    }
}
