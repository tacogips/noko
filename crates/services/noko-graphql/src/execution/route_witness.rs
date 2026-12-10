//! Dispatch evidence bound to a host-registered concrete direct driver.
use noko_runner::{
    dispatch::driver::DispatchDriver,
    runner::execution::{
        PublishedStepRoute, StagedStepOutput, StepExecutionDriver, StepFailure, StepPublication,
    },
};
use noko_session::{ExecutionId, SessionSnapshot, StepExecution};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::StepId,
    validate::{ValidatedStep, ValidatedWorkflow},
};
use serde_json::Value;
use std::{future::Future, pin::Pin, sync::Arc};
use tokio_util::sync::CancellationToken;

/// A host-owned binding of a stable identity to the exact driver instance.
pub struct DirectDriverRegistration {
    pub(super) identity: String,
    pub(super) driver: Arc<dyn StepExecutionDriver>,
}
impl DirectDriverRegistration {
    /// Register a concrete direct driver; identities must remain stable across restarts.
    pub fn new(
        identity: String,
        driver: Arc<dyn StepExecutionDriver>,
    ) -> Result<Self, &'static str> {
        if identity.is_empty() {
            return Err("empty direct driver identity");
        }
        Ok(Self { identity, driver })
    }
}

/// Immutable proof of the exact catalog-composed Gather executor and route.
pub struct CatalogGatherRouteWitness {
    pub(super) identity: String,
    pub(super) source: noko_workflow::model::WorkflowSourcePin,
    pub(super) node: noko_workflow::model::NodeId,
    pub(super) executor: Arc<dyn noko_session::PluginExecutor>,
}
impl CatalogGatherRouteWitness {
    pub(super) fn matches(&self, driver: &DispatchDriver, step: &ValidatedStep) -> bool {
        driver.workflow.definition.source_pin() == Some(&self.source)
            && step.step.node_id == self.node
            && matches!(
                driver.nodes.get(&self.node),
                Some(noko_runner::dispatch::driver::DispatchNode::Plugin { .. })
            )
            && matches!(&step.plugin_target, Some(noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id }) if canonical_id.as_str() == "noko/array-gather")
            && driver
                .plugin_executor
                .as_ref()
                .is_some_and(|executor| Arc::ptr_eq(executor, &self.executor))
    }
}

pub(super) const PROJECTION_ROUTE_IDENTITY: &str = "noko:projection:v1";
/// Route of a non-agent step in a claimed run. It
/// proves that the host dispatch table ran the step under the claim.
pub(super) const DISPATCH_ROUTE_IDENTITY: &str = "noko:dispatch:v1";

/// The host dispatch table, not a registered agent driver, runs these steps:
/// everything it does not delegate, and native container attempts, including
/// container-sandboxed commands. In a claimed run each records that route.
pub(super) fn dispatch_route(driver: &DispatchDriver, step: &ValidatedStep) -> bool {
    !driver.is_monitored_route(step) || driver.is_native_route(step)
}

/// The array-gather add-on, which only the host's granted witness may claim.
pub(super) fn is_array_gather(step: &ValidatedStep) -> bool {
    matches!(
        &step.plugin_target,
        Some(noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn { canonical_id })
            if canonical_id.as_str() == "noko/array-gather"
    )
}

/// Whether the host dispatch table runs a step under the claim. Every step it
/// does not delegate to a monitored driver qualifies: add-on and plugin steps
/// (git add-ons included), projections, sleep and placed steps, and native
/// container attempts. A call-free run claims on these alone, so that it can
/// resume after a crash. An array gather qualifies only through its granted
/// witness, never by dispatch.
pub(super) fn claims_by_dispatch(
    _calls: bool,
    driver: &DispatchDriver,
    step: &ValidatedStep,
) -> bool {
    dispatch_route(driver, step) && !is_array_gather(step)
}

/// The kind of a step, for the refusal of a launch that cannot be claimed.
pub(super) fn step_kind(driver: &DispatchDriver, step: &ValidatedStep) -> &'static str {
    use noko_runner::dispatch::driver::DispatchNode;
    use noko_workflow::model::NodeKind;
    let authored = driver.workflow.definition.authored();
    let node = authored
        .nodes
        .iter()
        .chain(&authored.node_registry)
        .find(|node| node.id == step.step.node_id);
    match (
        driver.nodes.get(&step.step.node_id),
        node.map(|node| &node.kind),
    ) {
        (Some(DispatchNode::Plugin { .. }), _) if is_array_gather(step) => "array-gather add-on",
        (Some(DispatchNode::Sleep { .. }), _) => "sleep",
        (Some(DispatchNode::Placed { .. }), _) => "placed",
        (Some(DispatchNode::Projection), _) => "projection",
        (Some(DispatchNode::Plugin { .. }), _) => "add-on",
        (_, Some(NodeKind::Agent(_))) => "agent",
        (_, Some(NodeKind::Command(_))) => "host command",
        (_, Some(NodeKind::Container(_))) => "container",
        _ => "monitored",
    }
}

/// Whether recovery of an interrupted step may run it again without an
/// operator: it has no effect outside the session.
pub(super) fn effect_free(driver: &DispatchDriver, step: &ValidatedStep) -> bool {
    use noko_runner::dispatch::driver::DispatchNode;
    matches!(
        driver.nodes.get(&step.step.node_id),
        Some(DispatchNode::Sleep { .. } | DispatchNode::Projection)
    )
}

pub(super) struct WitnessDriver<'a> {
    pub driver: &'a DispatchDriver,
    pub registration: Option<&'a DirectDriverRegistration>,
    pub factory: &'a dyn super::ExecutionFactory,
    pub store: &'a SqliteStore,
    pub owner: &'a str,
    pub gather: Option<&'a CatalogGatherRouteWitness>,
    pub fanout_cap: Option<usize>,
    pub external_callees:
        Option<&'a dyn noko_runner::runner::fanout::external::ExternalCalleeResolver>,
    /// The launch overrides cross-workflow callees inherit.
    pub limits: noko_runner::runner::execution::CalleeLaunchLimits,
}
impl StepExecutionDriver for WitnessDriver<'_> {
    fn end_session_run(&self, session: &noko_session::SessionId) {
        self.driver.end_session_run(session);
    }
    fn fanout_workspace_root(&self) -> Option<&std::path::Path> {
        self.driver.fanout_workspace_root()
    }
    fn callee_launch_limits(&self) -> noko_runner::runner::execution::CalleeLaunchLimits {
        self.limits
    }
    fn external_callees(
        &self,
    ) -> Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver> {
        self.external_callees
            .or_else(|| self.driver.external_callees())
    }
    fn max_fanout_concurrency(&self) -> usize {
        self.fanout_cap.map_or_else(
            || self.driver.max_fanout_concurrency(),
            |cap| self.driver.max_fanout_concurrency().min(cap),
        )
    }
    fn requires_step_teardown_proof(&self, step: &ValidatedStep) -> bool {
        self.driver.requires_step_teardown_proof(step)
    }
    fn supports_step_timeout(&self, step: &ValidatedStep) -> bool {
        self.driver.supports_step_timeout(step)
    }
    fn supports_workflow_step_timeout(
        &self,
        workflow: &ValidatedWorkflow,
        step: &ValidatedStep,
    ) -> bool {
        self.driver.supports_workflow_step_timeout(workflow, step)
    }
    fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
        self.driver.history_input(step, snapshot)
    }
    fn is_monitored_route(&self, step: &ValidatedStep) -> bool {
        self.driver.is_monitored_route(step)
    }
    fn is_native_route(&self, step: &ValidatedStep) -> bool {
        self.driver.is_native_route(step)
    }
    fn record_git_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
        claim: &dyn noko_session::ClaimedSessionStore,
    ) -> Result<(), StepFailure> {
        if dispatch_route(self.driver, step) {
            return claim
                .record_route(snapshot, execution, DISPATCH_ROUTE_IDENTITY)
                .map_err(|_| {
                    StepFailure::from("unable to record claimed dispatch route".to_owned())
                });
        }
        self.driver
            .record_git_route(step, snapshot, execution, claim)
    }
    fn git_attempt_request(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<Option<noko_session::GitAttemptRequest>, StepFailure> {
        self.driver.git_attempt_request(step, snapshot, execution)
    }
    fn execute_git_attempt<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        record: &'a noko_session::GitAttemptRecord,
        cancel: CancellationToken,
    ) -> noko_runner::runner::execution::GitAttemptFuture<'a> {
        self.driver
            .execute_git_attempt(step, snapshot, record, cancel)
    }
    fn execute_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a noko_runner::runner::execution::OwnedPluginExecution>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let projection = matches!(
                self.driver.nodes.get(&step.step.node_id),
                Some(noko_runner::dispatch::driver::DispatchNode::Projection)
            )
            .then_some(PROJECTION_ROUTE_IDENTITY);
            let identity = projection.or_else(|| {
                self.registration
                    .filter(|registration| {
                        self.factory.selects_registered_driver(
                            self.driver,
                            step,
                            snapshot,
                            &registration.driver,
                        )
                    })
                    .map(|registration| registration.identity.as_str())
            });
            self.store
                .record_execution_route(&snapshot.session_id, self.owner, execution, identity)
                .map_err(|_| StepFailure::from("unable to record dispatch route".to_owned()))?;
            self.driver
                .execute_owned(step, snapshot, execution, cancel, owned)
                .await
        })
    }
    fn execute_claimed_owned<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
        owned: Option<&'a noko_runner::runner::execution::OwnedPluginExecution>,
        claim: Option<&'a dyn noko_session::ClaimedSessionStore>,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let projection = matches!(
                self.driver.nodes.get(&step.step.node_id),
                Some(noko_runner::dispatch::driver::DispatchNode::Projection)
            )
            .then_some(PROJECTION_ROUTE_IDENTITY);
            let identity = projection
                .or_else(|| {
                    self.registration
                        .filter(|r| {
                            self.factory.selects_registered_driver(
                                self.driver,
                                step,
                                snapshot,
                                &r.driver,
                            )
                        })
                        .map(|r| r.identity.as_str())
                })
                .or_else(|| {
                    self.gather
                        .filter(|w| w.matches(self.driver, step))
                        .map(|w| w.identity.as_str())
                })
                .or_else(|| {
                    (claim.is_some() && dispatch_route(self.driver, step))
                        .then_some(DISPATCH_ROUTE_IDENTITY)
                });
            if let Some(claim) = claim {
                let identity = identity
                    .ok_or_else(|| StepFailure::from("unwitnessed claimed dispatch".to_owned()))?;
                claim
                    .record_route(snapshot, execution, identity)
                    .map_err(|_| {
                        StepFailure::from("unable to record claimed dispatch route".to_owned())
                    })?;
            } else {
                self.store
                    .record_execution_route(&snapshot.session_id, self.owner, execution, identity)
                    .map_err(|_| StepFailure::from("unable to record dispatch route".to_owned()))?;
            }
            self.driver
                .execute_owned(step, snapshot, execution, cancel, owned)
                .await
        })
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.execute_owned(step, snapshot, execution, cancel, None)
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
