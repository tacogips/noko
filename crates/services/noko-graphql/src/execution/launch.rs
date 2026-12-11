//! Trusted, owner-bound execution through the real sequential runner.
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use async_graphql::{ScalarType, async_trait::async_trait};
use noko_clock::Clock;
use noko_retention::exec_lock::{SessionExecutionLock, SessionExecutionLockRegistry};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::{WorkflowRunner, dispatch::MonitoredDriver, execution::SequentialRun},
};
use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore, StoreError};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{
        NodePayloads, PluginCatalog, ResolvedPluginAction, ValidatedWorkflow, ValidationContext,
    },
};
use serde_json::json;
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

use super::*;

mod controls;
pub use controls::LaunchControls;

#[path = "launch/admission_validation.rs"]
mod admission_validation;
#[path = "launch/callee_preflight.rs"]
mod callee_preflight;
pub use callee_preflight::{ExternalCalleePreflight, ExternalCalleePreflightFuture};
#[path = "launch/inbound.rs"]
mod inbound;
use admission_validation::{admission_without_source, source_pin_json, validate_source_admission};
pub use inbound::admit_callees;
use inbound::{calls_workflows, fans_out_externally};
#[path = "launch/linked.rs"]
mod linked;
pub use linked::LaunchLineage;
#[path = "continuation.rs"]
mod continuation;
#[path = "launch_overrides.rs"]
pub(super) mod launch_overrides;
#[path = "overrides.rs"]
mod overrides;
#[path = "recovery.rs"]
mod recovery;
#[path = "rerun.rs"]
mod rerun;

/// Resolved by the host catalog, never from request-supplied definitions.
pub struct TrustedWorkflow {
    pub name: String,
    pub definition: WorkflowDefinition,
    pub payloads: NodePayloads,
    pub catalog: PluginCatalog,
    pub actions: Vec<ResolvedPluginAction>,
    pub max_loop_iterations: u64,
}

/// Host-owned catalog and concrete validated dispatch construction.
pub trait ExecutionFactory: Send + Sync + 'static {
    /// Return host-authorized artifact bindings for durable admission. Implementations
    /// must derive this exclusively from host grants, never workflow input.
    fn artifact_binding(
        &self,
        _workflow: &TrustedWorkflow,
    ) -> Result<Option<serde_json::Value>, ExecutionRejection> {
        Ok(None)
    }
    /// Callee resolver (and drivers) of a claimed run whose drivers bring none.
    fn claimed_callees(
        &self,
    ) -> Option<Arc<dyn noko_runner::runner::fanout::external::ExternalCalleeResolver>> {
        None
    }
    /// Release resources after the session's terminal state has been persisted.
    fn complete_session(&self, _session: &SessionId) {}
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection>;
    /// Resolve the workflow and the authoritative digest of its effective instance atomically.
    /// Hosts without an instance provider fail closed for instance-specific launches.
    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        if instance.is_some() {
            return Err(unavailable());
        }
        Ok((self.resolve(name, None)?, None))
    }
    /// Read a durable registry receipt under the registry lock. Hosts without a
    /// registry binding fail closed rather than treating an unavailable lookup as absent.
    /// Implementations must return only the result of the locked, authenticated
    /// `RegistryService::pin_receipt` lookup for the supplied operation; an absent
    /// receipt must never stand in for an unavailable or failed lookup.
    fn pin_receipt(
        &self,
        _operation: &noko_registry::mutable::PinOperation,
    ) -> Result<Option<noko_registry::mutable::PinReceipt>, ExecutionRejection> {
        Err(unavailable())
    }
    /// Build dispatch from the workflow and the exact payloads accepted by preparation.
    /// A factory can look up each validated node's effective declaration by node ID.
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection>;
    /// Construct dispatch with the authenticated execution owner.
    fn driver_for_owner(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        _owner: &AuthenticatedOwner,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.driver(workflow, payloads)
    }
    /// Bind an event only for a host-initiated invocation.
    fn driver_for_inbound(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
        _event: &super::TrustedInboundEvent,
        _session: &SessionId,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let _ = (workflow, payloads, owner);
        Err(reject(
            "INVALID_EXECUTION",
            "Inbound events are unsupported",
        ))
    }
    /// Check the exact registered driver selected by this dispatch route.
    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &noko_workflow::validate::ValidatedStep,
        snapshot: &SessionSnapshot,
        driver: &Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
    ) -> bool {
        dispatch.selects_monitored_driver(step, snapshot, driver)
    }
    /// Return only a host-composed witness for the exact pinned Gather route.
    fn gather_route_witness(
        &self,
        _dispatch: &DispatchDriver,
    ) -> Option<super::CatalogGatherRouteWitness> {
        None
    }
    /// Construct the concrete monitored executor for validated watchdog overrides.
    fn monitored_driver(
        &self,
        _workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        Err(reject(
            "UNSUPPORTED_OVERRIDE",
            "Watchdog override is not supported",
        ))
    }
}

struct LiveRun {
    owner: String,
    workflow: String,
    cancel: CancellationToken,
    completion: watch::Receiver<bool>,
}
struct LiveGuard {
    runs: Arc<Mutex<HashMap<String, LiveRun>>>,
    id: String,
}
impl Drop for LiveGuard {
    fn drop(&mut self) {
        if let Ok(mut runs) = self.runs.lock() {
            runs.remove(&self.id);
        }
    }
}

/// Provider composed with trusted catalog, concrete dispatch factory and runtime store.
pub struct SqliteExecutionProvider {
    store: Arc<SqliteStore>,
    factory: Arc<dyn ExecutionFactory>,
    clock: Arc<dyn Clock>,
    runs: Arc<Mutex<HashMap<String, LiveRun>>>,
    rerun_destinations: Arc<Mutex<HashMap<String, String>>>,
    locks: Option<Arc<SessionExecutionLockRegistry>>,
    local_routes: bool,
    direct_driver: Option<Arc<super::route_witness::DirectDriverRegistration>>,
    external_callee_preflight: Option<Arc<dyn ExternalCalleePreflight>>,
}
impl SqliteExecutionProvider {
    #[must_use]
    pub fn new(
        store: Arc<SqliteStore>,
        factory: Arc<dyn ExecutionFactory>,
        clock: Arc<dyn Clock>,
    ) -> Self {
        Self {
            store,
            factory,
            clock,
            runs: Arc::new(Mutex::new(HashMap::new())),
            rerun_destinations: Arc::new(Mutex::new(HashMap::new())),
            locks: None,
            local_routes: false,
            direct_driver: None,
            external_callee_preflight: None,
        }
    }

    /// Install host-owned request-scoped external callee preparation.
    #[must_use]
    pub fn with_external_callee_preflight(
        mut self,
        preflight: Arc<dyn ExternalCalleePreflight>,
    ) -> Self {
        self.external_callee_preflight = Some(preflight);
        self
    }

    /// Bind the concrete host-owned direct driver used for dispatch evidence.
    #[must_use]
    pub fn with_direct_driver(
        mut self,
        registration: super::route_witness::DirectDriverRegistration,
    ) -> Self {
        self.direct_driver = Some(Arc::new(registration));
        self
    }

    /// Opt in to validated, sequential local route publication.
    #[must_use]
    pub fn with_local_routes(mut self) -> Self {
        self.local_routes = true;
        self
    }

    fn admitted_driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let driver = self.factory.driver_for_owner(workflow, payloads, owner)?;
        if *driver.workflow != *workflow {
            return Err(reject(
                "INVALID_EXECUTION",
                "Dispatch workflow does not match validation",
            ));
        }
        if self.local_routes {
            if driver
                .nodes
                .values()
                .any(|node| matches!(node, DispatchNode::Placed { .. }))
            {
                return Err(reject("INVALID_EXECUTION", "Local dispatch required"));
            }
            driver
                .with_local_routes(payloads)
                .map_err(|_| reject("INVALID_EXECUTION", "Local publication is not supported"))
        } else {
            Ok(driver)
        }
    }

    fn admitted_driver_for_event(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &AuthenticatedOwner,
        event: Option<&super::TrustedInboundEvent>,
        session: &SessionId,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let Some(event) = event else {
            return self.admitted_driver(workflow, payloads, owner);
        };
        let driver = self
            .factory
            .driver_for_inbound(workflow, payloads, owner, event, session)?;
        if *driver.workflow != *workflow {
            return Err(reject(
                "INVALID_EXECUTION",
                "Dispatch workflow does not match validation",
            ));
        }
        if self.local_routes {
            if driver
                .nodes
                .values()
                .any(|node| matches!(node, DispatchNode::Placed { .. }))
            {
                return Err(reject("INVALID_EXECUTION", "Local dispatch required"));
            }
            driver
                .with_local_routes(payloads)
                .map_err(|_| reject("INVALID_EXECUTION", "Local publication is not supported"))
        } else {
            Ok(driver)
        }
    }

    fn override_driver(
        &self,
        workflow: &ValidatedWorkflow,
        driver: &mut DispatchDriver,
        payloads: &NodePayloads,
        policy: &noko_workflow::model::StallRecoveryPolicy,
    ) -> Result<serde_json::Value, ExecutionRejection> {
        let concrete = self.factory.monitored_driver(workflow, payloads)?;
        let bindings = overrides::bindings(workflow, driver, &concrete, policy)?;
        let monitored = concrete.with_step_policies(bindings.clone()).map_err(|_| {
            reject(
                "INVALID_EXECUTION",
                "Watchdog driver does not match validated steps",
            )
        })?;
        if monitored.bindings() != &bindings {
            return Err(reject(
                "INVALID_EXECUTION",
                "Watchdog policy binding mismatch",
            ));
        }
        let effective = overrides::witness(monitored.bindings());
        driver.monitored = Arc::new(monitored);
        Ok(effective)
    }

    /// The direct-driver registration for a run whose monitored executor was
    /// replaced by a validated watchdog override. When the pre-override
    /// executor was the registered one, the same stable identity is bound to
    /// the overriding executor for this run only; any other driver stays
    /// unregistered and keeps the host registration unchanged.
    fn run_registration(
        &self,
        before: &Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
        driver: &DispatchDriver,
    ) -> Option<Arc<super::route_witness::DirectDriverRegistration>> {
        let registration = self.direct_driver.as_ref()?;
        if Arc::ptr_eq(before, &registration.driver)
            && !Arc::ptr_eq(&driver.monitored, &registration.driver)
        {
            return super::route_witness::DirectDriverRegistration::new(
                registration.identity.clone(),
                driver.monitored.clone(),
            )
            .ok()
            .map(Arc::new);
        }
        Some(registration.clone())
    }

    /// Enable durable recovery using the host-pinned lock registry shared with GC.
    #[must_use]
    pub fn with_execution_locks(mut self, locks: Arc<SessionExecutionLockRegistry>) -> Self {
        self.locks = Some(locks);
        self
    }

    async fn acquire_lock(&self, id: &str) -> Result<SessionExecutionLock, ExecutionRejection> {
        let registry = self.locks.clone().ok_or_else(unavailable)?;
        let id = id.to_owned();
        tokio::task::spawn_blocking(move || registry.acquire(&id, false))
            .await
            .map_err(|_| unavailable())?
            .map_err(|_| unavailable())
    }
}
fn reject(code: &str, message: &str) -> ExecutionRejection {
    ExecutionRejection {
        code: code.into(),
        message: message.into(),
    }
}
fn unavailable() -> ExecutionRejection {
    reject(
        "SESSION_CONTROL_UNAVAILABLE",
        "Durable session control is not available",
    )
}

fn loop_admission(input: Option<u64>, trusted: u64, max_steps: Option<u64>) -> serde_json::Value {
    json!({
        "version": 1,
        "input": input,
        "trusted": trusted,
        "effective": input.unwrap_or(trusted),
        "maxSteps": max_steps,
    })
}

fn recover_loop_iterations(
    metadata: &serde_json::Value,
    witness: &serde_json::Value,
    trusted: u64,
    max_steps: Option<u64>,
    admission: Option<&serde_json::Value>,
) -> Result<(u64, Option<serde_json::Value>), ExecutionRejection> {
    match (
        metadata.get("_nokoLoopOverrideVersion"),
        witness.get("loopOverride"),
        admission,
    ) {
        (None, None, None) => Ok((trusted, None)),
        (Some(marker), Some(config), Some(admission)) => {
            let input = match config.get("input") {
                Some(serde_json::Value::Null) => None,
                Some(value) => Some(
                    value
                        .as_u64()
                        .filter(|n| *n > 0 && *n <= i32::MAX as u64)
                        .ok_or_else(unavailable)?,
                ),
                None => return Err(unavailable()),
            };
            let expected = json!({"version": 1, "input": input, "trusted": trusted});
            let effective = input.unwrap_or(trusted);
            if *config != expected
                || *marker != expected
                || !(*admission == loop_admission(input, trusted, max_steps)
                    || matches!(
                        admission.get("version").and_then(|v| v.as_u64()),
                        Some(2 | 3)
                    ) && admission_without_source(admission).as_ref()
                        == Some(&timeout_admission(
                            input,
                            trusted,
                            max_steps,
                            admission.get("defaultTimeoutMs").and_then(|v| v.as_u64()),
                        )))
                || witness["maxLoopIterations"].as_u64() != Some(effective)
            {
                return Err(unavailable());
            }
            Ok((effective, Some(expected)))
        }
        _ => Err(unavailable()),
    }
}

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn loop_admission(
        input: Option<u64>,
        trusted: u64,
        max_steps: Option<u64>,
    ) -> serde_json::Value {
        super::loop_admission(input, trusted, max_steps)
    }

    pub fn recover_loop_iterations(
        metadata: &serde_json::Value,
        witness: &serde_json::Value,
        trusted: u64,
        max_steps: Option<u64>,
        admission: Option<&serde_json::Value>,
    ) -> Option<u64> {
        super::recover_loop_iterations(metadata, witness, trusted, max_steps, admission)
            .ok()
            .map(|(value, _)| value)
    }
}

// Version 2 extends the independent admission record; version 1 remains readable.
fn timeout_admission(
    input: Option<u64>,
    trusted: u64,
    max_steps: Option<u64>,
    timeout: Option<u64>,
) -> serde_json::Value {
    json!({"version": 2, "input": input, "trusted": trusted,
        "effective": input.unwrap_or(trusted), "maxSteps": max_steps,
        "defaultTimeoutMs": timeout})
}

fn recover_default_timeout(
    metadata: &serde_json::Value,
    witness: &serde_json::Value,
    admission: Option<&serde_json::Value>,
) -> Result<Option<u64>, ExecutionRejection> {
    match admission
        .and_then(|v| v.get("version"))
        .and_then(|v| v.as_u64())
    {
        None | Some(1)
            if metadata.get("_nokoDefaultTimeoutVersion").is_none()
                && witness.get("defaultTimeoutMs").is_none() =>
        {
            Ok(None)
        }
        Some(2 | 3) => {
            let value = admission
                .and_then(|v| v.get("defaultTimeoutMs"))
                .ok_or_else(unavailable)?;
            let timeout = match value {
                serde_json::Value::Null => None,
                _ => Some(
                    value
                        .as_u64()
                        .filter(|n| *n > 0 && *n <= i32::MAX as u64)
                        .ok_or_else(unavailable)?,
                ),
            };
            if metadata.get("_nokoDefaultTimeoutVersion") != Some(&json!(1))
                || witness.get("defaultTimeoutMs") != Some(value)
            {
                return Err(unavailable());
            }
            Ok(timeout)
        }
        _ => Err(unavailable()),
    }
}

#[async_trait]
impl ExecutionProvider for SqliteExecutionProvider {
    fn manager_store(&self) -> Option<Arc<SqliteStore>> {
        Some(Arc::clone(&self.store))
    }
    async fn workflow_execution(
        &self,
        principal: &ExecutionPrincipal,
        id: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        let store = Arc::clone(&self.store);
        let principal = principal.clone();
        let id = id.to_owned();
        crate::offload::offload(
            || reject("EXECUTION_READ_FAILED", "Unable to read workflow execution"),
            move || SqliteExecutionReader::new(store).workflow_execution(&principal, &id),
        )
        .await
    }
    async fn execute_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_inbound_workflow(principal, input, None).await
    }
    async fn execute_workflow_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_with_lineage(
            principal,
            input,
            None,
            LaunchControls::default(),
            LaunchLineage::root(),
            options,
            false,
        )
        .await
    }
    async fn rerun_session(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.rerun_owned(
            principal,
            input,
            RerunSessionOptionsInput::default(),
            false,
            None,
        )
        .await
    }
    async fn rerun_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
        options: RerunSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.rerun_owned(principal, input, options, false, None)
            .await
    }
    async fn resume_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_owned(principal, input).await
    }
    async fn resume_session_with_options(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
        options: ResumeSessionOptionsInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_with_options_controlled(principal, input, options, LaunchControls::default())
            .await
    }
    async fn continue_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        self.continue_owned(principal, input).await
    }
    async fn stop_session(
        &self,
        principal: &ExecutionPrincipal,
        input: StopSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        if input.reason.is_some() || input.manager_session_id.is_some() {
            return Err(reject(
                "UNSUPPORTED_OVERRIDE",
                "Stop options are not supported",
            ));
        }
        let id = SessionId::new(&input.session_id)
            .map_err(|_| reject("SESSION_NOT_RUNNING", "Session is not running"))?;
        let owned = self
            .store
            .try_load_owned_snapshot(&id, principal.id())
            .map_err(|_| reject("EXECUTION_READ_FAILED", "Unable to read workflow execution"))?;
        let Some((_, snapshot)) = owned else {
            return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
        };
        if snapshot.workflow_id.as_str() != input.workflow_id {
            return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
        }
        let live = {
            let runs = self
                .runs
                .try_lock()
                .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?;
            let destinations = self
                .rerun_destinations
                .lock()
                .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?;
            let source = destinations.iter().find_map(|(source, destination)| {
                (destination == &input.session_id).then_some(source)
            });
            let run = runs
                .get(&input.session_id)
                .or_else(|| source.and_then(|source| runs.get(source)))
                .filter(|run| run.owner == principal.id() && run.workflow == input.workflow_id);
            match run {
                Some(run) if run.cancel.is_cancelled() => {
                    return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
                }
                Some(run) => {
                    run.cancel.cancel();
                    Some((
                        run.completion.clone(),
                        destinations
                            .get(&input.session_id)
                            .cloned()
                            .unwrap_or_else(|| input.session_id.clone()),
                    ))
                }
                None => None,
            }
        };
        // Nothing here drives it: end a run a stopped process left running.
        let Some((mut completion, destination)) = live else {
            return self.cancel_orphaned(principal, &id).await;
        };
        while !*completion.borrow_and_update() {
            completion
                .changed()
                .await
                .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        }
        let destination_id = SessionId::new(&destination)
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        let (_, snapshot) = self
            .store
            .try_load_owned_snapshot(&destination_id, principal.id())
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?
            .filter(|(_, snapshot)| {
                snapshot.workflow_id.as_str() == input.workflow_id && snapshot.status.is_terminal()
            })
            .ok_or_else(|| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        let status = match snapshot.status {
            SessionStatus::Completed => "completed",
            SessionStatus::Failed => "failed",
            SessionStatus::Cancelled => "cancelled",
            _ => return Err(reject("EXECUTION_FAILED", "Workflow execution failed")),
        };
        Ok(SessionMutationPayload {
            result: ControlPlaneResult {
                accepted: true,
                status: "found".into(),
                diagnostics: vec![],
            },
            session_id: Some(destination),
            status: Some(status.into()),
            lineage: Some(SessionLineage {
                session_id: snapshot.session_id.as_str().into(),
                parent_session_id: snapshot.parent_session_id.map(|id| id.as_str().into()),
                root_session_id: snapshot.root_session_id.as_str().into(),
                entry_mode: "resume".into(),
                source_step_id: snapshot.current_step_id.map(|id| id.as_str().into()),
            }),
        })
    }
}

#[path = "launch/owned_store.rs"]
mod owned_store;
use owned_store::OwnedStore;
#[path = "launch/orphan.rs"]
mod orphan;

#[cfg(all(test, unix))]
#[path = "launch_tests.rs"]
mod tests;

#[cfg(test)]
mod loop_override_tests;
