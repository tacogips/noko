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
        agent::{AgentAttempt, execute_agent, with_step_input},
        stdio::{StdioAttempt, execute_stdio, stdio_payload},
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

mod workspace_output;
pub use workspace_output::FanoutWorkspaceOutput;

/// A configured supported node executor; callers must derive configuration from preflight.
#[allow(
    clippy::large_enum_variant,
    reason = "one value per configured node; boxing the policies buys nothing"
)]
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
    /// Host-authorized workspace for fanout change evidence. A host binds it on
    /// [`MonitoredDriver::output`] with [`FanoutWorkspaceOutput`].
    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        None
    }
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
    fn end_session_run(&self, session: &noko_session::SessionId) {
        for config in self.nodes.values() {
            if let MonitoredKind::Agent { adapter, .. } = &config.kind {
                adapter.end_session_run(session);
            }
        }
    }

    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.output.fanout_workspace_root()
    }

    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.nodes.get(&step.step.node_id).is_some_and(|config| {
            let policy = match &config.kind {
                MonitoredKind::Agent { adapter, .. } => adapter.teardown_policy(),
                MonitoredKind::Stdio { executor, .. } => executor.teardown_policy(),
            };
            !matches!(policy, LegacyTeardownPolicy::Unverified)
        })
    }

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

    fn execute_with_stall_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: Option<&'a dyn MonitoredOutput>,
        policy: &'a ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_using_policy(
            step,
            snapshot,
            execution_id,
            cancel,
            output.unwrap_or(self.output.as_ref()),
            Some(policy),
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
            if let Some(observer) = &self.observer {
                observer.session_started(&snapshot.session_id);
                observer.node_started(&snapshot.session_id);
            }
            let policy = policy.unwrap_or(&config.stall);
            let (environment, payload) = match &config.kind {
                MonitoredKind::Agent { adapter, .. } => {
                    let environment = adapter.handover_environment();
                    let with_input = with_step_input(&config.payload, snapshot, &step.step.id);
                    let payload = handover::attempt_payload(handover::PayloadRequest {
                        step,
                        snapshot,
                        execution_id,
                        payload: &with_input,
                        template: &policy.handover_prompt_template,
                        environment: &environment,
                        clock: self.clock.as_ref(),
                        cancel: &cancel,
                        deadline: config.deadline,
                    })
                    .await?;
                    (environment, payload)
                }
                MonitoredKind::Stdio { executor, .. } => (
                    HandoverEnvironment::default(),
                    stdio_payload(&**executor, &config.payload, snapshot, step),
                ),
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
                    if let Some(observer) = &self.observer {
                        observer.stalled(&snapshot.session_id, outcome);
                    }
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
                        let mut ctx = ctx;
                        ctx.events = crate::usage::observe_agent(ctx.events);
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
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.driver.end_session_run(session);
    }

    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        matches!(self.bindings.get(&step.step.id), Some((node, _)) if node == &step.step.node_id)
            && self.driver.supports_step_timeout(step)
    }

    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.driver.fanout_workspace_root()
    }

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

    fn callee_launch_limits(&self) -> crate::runner::execution::CalleeLaunchLimits {
        self.driver.callee_launch_limits()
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

    fn execute_with_stall_policy<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
        output: Option<&'a dyn MonitoredOutput>,
        _policy: &'a ResolvedStallPolicy,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_with_publication(
            step,
            snapshot,
            execution_id,
            cancel,
            output.unwrap_or(self.driver.output.as_ref()),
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
mod tests;
