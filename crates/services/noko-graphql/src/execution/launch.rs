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

#[path = "launch/inbound.rs"]
mod inbound;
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
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection>;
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
        _owner: &str,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.driver(workflow, payloads)
    }
    /// Bind an event only for a host-initiated invocation.
    fn driver_for_inbound(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        owner: &str,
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

struct OwnedStore<'a> {
    store: &'a SqliteStore,
    id: SessionId,
    owner: &'a str,
    name: &'a str,
    admission: &'a serde_json::Value,
    created: Mutex<bool>,
    inbound: Option<&'a super::TrustedInboundEvent>,
    receipt_error: Mutex<Option<&'static str>>,
}
impl noko_session::GitFinalizationStore for OwnedStore<'_> {
    fn stage_git_attempt(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.stage_git_attempt(request, self.owner)
    }
    fn git_attempt_for_reentry(
        &self,
        request: &noko_session::GitAttemptRequest,
    ) -> Result<noko_session::GitAttemptRecord, noko_session::GitLineageError> {
        if request.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.git_attempt_for_reentry(request, self.owner)
    }
    fn settle_git_attempt(
        &self,
        record: &noko_session::GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &noko_session::GitDisposition,
    ) -> Result<(), noko_session::GitLineageError> {
        if record.binding.session_id != self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store
            .settle_git_attempt(record, self.owner, expected, next, disposition)
    }
    fn git_finalization_receipts(
        &self,
        session: &SessionId,
    ) -> Result<Vec<noko_session::GitFinalizationReceipt>, noko_session::GitLineageError> {
        if session != &self.id {
            return Err(noko_session::GitLineageError::Unresolved);
        }
        self.store.git_finalization_receipts(session, self.owner)
    }
}
impl SessionStore for OwnedStore<'_> {
    fn git_finalization_store(&self) -> Option<&dyn noko_session::GitFinalizationStore> {
        Some(self)
    }
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        if session != &self.id {
            return Err(StoreError::InvalidId);
        }
        self.store
            .reserve_attempt_proof(session, self.owner, execution)
    }
    fn settle_attempt_proof(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        if session != &self.id {
            return Err(StoreError::InvalidId);
        }
        self.store
            .settle_attempt_proof(session, self.owner, execution)
    }
    fn review_receipt(
        &self,
        session: &SessionId,
        execution: &noko_session::ExecutionId,
    ) -> Result<Option<noko_session::AcceptedReviewReceipt>, StoreError> {
        self.store.review_receipt(session, execution)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        if snapshot.session_id != self.id {
            return Err(StoreError::InvalidId);
        }
        let mut created = self
            .created
            .lock()
            .map_err(|_| StoreError::Backend("execution store lock poisoned".into()))?;
        if !*created {
            if snapshot.status != SessionStatus::Created {
                return Err(StoreError::InvalidHistory(
                    "first snapshot must be created".into(),
                ));
            }
            self.create_initial(snapshot, None)?;
            *created = true;
            Ok(())
        } else {
            self.store.save(snapshot)
        }
    }
}

impl OwnedStore<'_> {
    fn create_initial(
        &self,
        snapshot: &SessionSnapshot,
        generation: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut receipt_failure = None;
        let result = self.store.immediate_transaction(|tx| {
            if let Some(event) = self.inbound
                && let Err(error) = noko_store_sqlite::inbound_receipts::claim_inbound_receipt_in(
                    tx,
                    &event.origin,
                    event.workflow_id.as_str(),
                    &event.receipt,
                    snapshot.session_id.as_str(),
                )
            {
                receipt_failure = Some(match &error {
                    StoreError::InvocationConflict => "INBOUND_RECEIPT_DUPLICATE",
                    StoreError::InvalidId => "INVALID_EXECUTION",
                    StoreError::InvalidLimit { .. } => "INBOUND_RECEIPT_CAPACITY",
                    _ => "INBOUND_RECEIPT_UNAVAILABLE",
                });
                return Err(error);
            }
            if let Some(generation) = generation {
                noko_store_sqlite::attempt_proof::create_claimed_in(
                    tx,
                    snapshot,
                    self.owner,
                    self.name,
                    self.admission,
                    generation,
                )
            } else {
                noko_store_sqlite::session::create_owned_with_admission_in(
                    tx,
                    snapshot,
                    self.owner,
                    self.name,
                    self.admission,
                )
            }
        });
        if result.is_err() && self.inbound.is_some() {
            // No initial session committed, so a storage failure is safe to retry.
            if let Ok(mut failure) = self.receipt_error.lock() {
                *failure = Some(receipt_failure.unwrap_or("INBOUND_RECEIPT_UNAVAILABLE"));
            }
        }
        result
    }

    fn save_review(
        &self,
        snapshot: &SessionSnapshot,
        publication: &noko_store_sqlite::session::ReviewPublication<'_>,
    ) -> Result<(), StoreError> {
        if snapshot.session_id != self.id {
            return Err(StoreError::InvalidId);
        }
        let created = self
            .created
            .lock()
            .map_err(|_| StoreError::Backend("execution store lock poisoned".into()))?;
        if !*created {
            return Err(StoreError::InvalidHistory(
                "first snapshot must be created".into(),
            ));
        }
        self.store.save_review_publication(snapshot, publication)
    }
}

impl noko_session::ReviewPublisher for OwnedStore<'_> {
    fn save_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        self.save_review(
            snapshot,
            &noko_store_sqlite::session::ReviewPublication::Stage {
                snapshot,
                execution,
            },
        )
    }
    fn check_review_stage(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
    ) -> Result<bool, StoreError> {
        noko_session::ReviewPublisher::check_review_stage(self.store, snapshot, execution)
    }
    fn save_published_review(
        &self,
        snapshot: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
        receipt: &noko_session::AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        self.save_review(
            snapshot,
            &noko_store_sqlite::session::ReviewPublication::Receipt {
                snapshot,
                execution,
                receipt,
            },
        )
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
    reader: SqliteExecutionReader,
    factory: Arc<dyn ExecutionFactory>,
    clock: Arc<dyn Clock>,
    runs: Arc<Mutex<HashMap<String, LiveRun>>>,
    rerun_destinations: Arc<Mutex<HashMap<String, String>>>,
    locks: Option<Arc<SessionExecutionLockRegistry>>,
    local_routes: bool,
    direct_driver: Option<Arc<super::route_witness::DirectDriverRegistration>>,
}
impl SqliteExecutionProvider {
    #[must_use]
    pub fn new(
        store: Arc<SqliteStore>,
        factory: Arc<dyn ExecutionFactory>,
        clock: Arc<dyn Clock>,
    ) -> Self {
        Self {
            reader: SqliteExecutionReader::new(store.clone()),
            store,
            factory,
            clock,
            runs: Arc::new(Mutex::new(HashMap::new())),
            rerun_destinations: Arc::new(Mutex::new(HashMap::new())),
            locks: None,
            local_routes: false,
            direct_driver: None,
        }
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
        owner: &str,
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
        owner: &str,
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

fn source_pin_json(pin: &noko_workflow::model::WorkflowSourcePin) -> serde_json::Value {
    json!({"originId": pin.origin_id, "mutableRegistryDigest": pin.mutable_registry_digest, "definitionRevision": pin.definition_revision})
}

fn admission_without_source(admission: &serde_json::Value) -> Option<serde_json::Value> {
    let mut result = admission.clone();
    if result.get("version")?.as_u64()? == 3 {
        let source = result.get("workflowSource")?.as_object()?;
        if source.len() != 3
            || ["originId", "mutableRegistryDigest", "definitionRevision"]
                .iter()
                .any(|key| {
                    source
                        .get(*key)
                        .and_then(|v| v.as_str())
                        .is_none_or(str::is_empty)
                })
        {
            return None;
        }
        let object = result.as_object_mut()?;
        object.remove("workflowSource");
        object.insert("version".into(), json!(2));
    }
    Some(result)
}

fn validate_source_admission(
    admission: Option<&serde_json::Value>,
    trusted: &TrustedWorkflow,
) -> Result<(), ExecutionRejection> {
    if admission
        .and_then(|v| v.get("version"))
        .and_then(|v| v.as_u64())
        == Some(3)
    {
        let pin = trusted.definition.source_pin().ok_or_else(unavailable)?;
        if admission.and_then(|v| v.get("workflowSource")) != Some(&source_pin_json(pin)) {
            return Err(unavailable());
        }
    }
    Ok(())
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
    async fn workflow_execution(
        &self,
        principal: &ExecutionPrincipal,
        id: &str,
    ) -> Result<Option<WorkflowExecutionSummary>, ExecutionRejection> {
        self.reader.workflow_execution(principal, id)
    }
    async fn execute_workflow(
        &self,
        principal: &ExecutionPrincipal,
        input: ExecuteWorkflowInput,
    ) -> Result<ExecuteWorkflowPayload, ExecutionRejection> {
        self.execute_inbound_workflow(principal, input, None).await
    }
    async fn rerun_session(
        &self,
        principal: &ExecutionPrincipal,
        input: RerunSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.rerun_owned(principal, input).await
    }
    async fn resume_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ResumeSessionInput,
    ) -> Result<SessionMutationPayload, ExecutionRejection> {
        self.resume_owned(principal, input).await
    }
    async fn continue_session(
        &self,
        principal: &ExecutionPrincipal,
        input: ContinueSessionInput,
    ) -> Result<ControlPlaneResult, ExecutionRejection> {
        // Upstream continuation delegates to resume; input is not applied to session state.
        let result = self
            .resume_owned(
                principal,
                ResumeSessionInput {
                    workflow_id: input.workflow_id,
                    session_id: input.session_id,
                    manager_session_id: None,
                },
            )
            .await?;
        Ok(result.result)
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
            .try_load_owned_snapshot(&id, &principal.id)
            .map_err(|_| reject("EXECUTION_READ_FAILED", "Unable to read workflow execution"))?;
        let Some((_, snapshot)) = owned else {
            return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
        };
        if snapshot.workflow_id.as_str() != input.workflow_id {
            return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
        }
        let (mut completion, destination) = {
            let runs = self
                .runs
                .try_lock()
                .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?;
            let run = runs
                .get(&input.session_id)
                .filter(|run| run.owner == principal.id && run.workflow == input.workflow_id)
                .ok_or_else(|| reject("SESSION_NOT_RUNNING", "Session is not running"))?;
            if run.cancel.is_cancelled() {
                return Err(reject("SESSION_NOT_RUNNING", "Session is not running"));
            }
            run.cancel.cancel();
            (
                run.completion.clone(),
                self.rerun_destinations
                    .lock()
                    .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?
                    .get(&input.session_id)
                    .cloned()
                    .unwrap_or_else(|| input.session_id.clone()),
            )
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
            .try_load_owned_snapshot(&destination_id, &principal.id)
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

#[cfg(all(test, unix))]
#[path = "launch_tests.rs"]
mod tests;

#[cfg(test)]
mod loop_override_tests {
    use super::*;

    #[test]
    fn durable_loop_config_checks_both_markers_and_trusted_default() {
        let config = json!({"version": 1, "input": 2, "trusted": 3});
        let metadata = json!({"_nokoLoopOverrideVersion": config});
        let witness = json!({"loopOverride": config, "maxLoopIterations": 2});
        let admission = loop_admission(Some(2), 3, Some(5));
        let check = |metadata: &_, witness: &_, trusted, steps, admission| {
            recover_loop_iterations(metadata, witness, trusted, steps, admission)
        };
        assert_eq!(
            check(&metadata, &witness, 3, Some(5), Some(&admission))
                .unwrap()
                .0,
            2
        );
        assert!(check(&json!({}), &witness, 3, Some(5), Some(&admission)).is_err());
        assert!(check(&metadata, &json!({}), 3, Some(5), Some(&admission)).is_err());
        assert!(check(&metadata, &witness, 4, Some(5), Some(&admission)).is_err());
        assert!(check(&metadata, &witness, 3, Some(6), Some(&admission)).is_err());
        assert!(check(&metadata, &witness, 3, Some(5), None).is_err());
        assert_eq!(check(&json!({}), &json!({}), 0, None, None).unwrap().0, 0);
        assert!(check(&json!({}), &json!({}), 3, Some(5), Some(&admission)).is_err());
        let edited = json!({"version": 1, "input": 1, "trusted": 3});
        let metadata = json!({"_nokoLoopOverrideVersion": edited});
        let witness = json!({"loopOverride": edited, "maxLoopIterations": 1});
        assert!(check(&metadata, &witness, 3, Some(5), Some(&admission)).is_err());
    }
    #[test]
    fn durable_timeout_admission_rejects_coordinated_metadata_changes() {
        let admission = timeout_admission(None, 3, Some(5), Some(45));
        let metadata = json!({"_nokoDefaultTimeoutVersion": 1});
        let witness = json!({"defaultTimeoutMs": 45});
        assert_eq!(
            recover_default_timeout(&metadata, &witness, Some(&admission)).unwrap(),
            Some(45)
        );
        assert!(recover_default_timeout(&json!({}), &json!({}), Some(&admission)).is_err());
        assert!(
            recover_default_timeout(
                &metadata,
                &json!({"defaultTimeoutMs": 46}),
                Some(&admission)
            )
            .is_err()
        );
        assert_eq!(
            recover_default_timeout(
                &json!({}),
                &json!({}),
                Some(&loop_admission(None, 3, Some(5)))
            )
            .unwrap(),
            None
        );
        assert_eq!(
            recover_default_timeout(&json!({}), &json!({}), None).unwrap(),
            None
        );
        let empty = timeout_admission(None, 3, Some(5), None);
        assert_eq!(
            recover_default_timeout(&metadata, &json!({"defaultTimeoutMs": null}), Some(&empty))
                .unwrap(),
            None
        );
        for invalid in [json!(0), json!(2147483648_i64), json!(-1), json!("45")] {
            let mut altered = admission.clone();
            altered["defaultTimeoutMs"] = invalid.clone();
            assert!(
                recover_default_timeout(
                    &metadata,
                    &json!({"defaultTimeoutMs": invalid}),
                    Some(&altered)
                )
                .is_err()
            );
        }
    }
}
