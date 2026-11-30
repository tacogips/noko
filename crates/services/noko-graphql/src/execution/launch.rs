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
    /// Build dispatch from the workflow and the exact payloads accepted by preparation.
    /// A factory can look up each validated node's effective declaration by node ID.
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection>;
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
    created: Mutex<bool>,
}
impl SessionStore for OwnedStore<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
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
            self.store
                .create_owned_snapshot(snapshot, self.owner, self.name)?;
            *created = true;
            Ok(())
        } else {
            self.store.save(snapshot)
        }
    }
}

impl OwnedStore<'_> {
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
        }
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
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let driver = self.factory.driver(workflow, payloads)?;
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
        if principal.id.is_empty() {
            return Err(reject("INVALID_EXECUTION", "Owner identity is required"));
        }
        if input.node_patch.is_some()
            || input.max_concurrency.is_some()
            || input.max_loop_iterations.is_some()
            || input.disable_default_loop_guard.is_some()
            || input.default_timeout_ms.is_some()
            || input.bot_id.is_some()
        {
            return Err(reject(
                "UNSUPPORTED_OVERRIDE",
                "Execution override is not supported",
            ));
        }
        let stall_recovery = input.stall_recovery.map(overrides::parse).transpose()?;
        let max_steps = input
            .max_steps
            .map(|n| {
                u64::try_from(n)
                    .ok()
                    .filter(|n| *n > 0)
                    .ok_or_else(|| reject("INVALID_EXECUTION", "maxSteps must be positive"))
            })
            .transpose()?;
        let variables = input
            .runtime_variables
            .map(|v| v.to_value().into_json())
            .transpose()
            .map_err(|_| reject("INVALID_EXECUTION", "Invalid runtime variables"))?
            .unwrap_or_else(|| json!({}));
        let trusted = self
            .factory
            .resolve(&input.workflow_name, input.instance_identity.as_deref())?;
        let context = ValidationContext {
            catalog: &trusted.catalog,
            actions: &trusted.actions,
        };
        let request = || PreflightRequest {
            definition: trusted.definition.clone(),
            payloads: &trusted.payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps,
            max_loop_iterations: trusted.max_loop_iterations,
            stall_recovery: stall_recovery.as_ref(),
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let validated = runner
            .prepare(request(), &context)
            .map_err(|_| reject("INVALID_EXECUTION", "Workflow failed validation"))?;
        let mut driver = self.admitted_driver(&validated.workflow, &trusted.payloads)?;
        let effective_stall = stall_recovery
            .as_ref()
            .map(|policy| {
                self.override_driver(&validated.workflow, &mut driver, &trusted.payloads, policy)
            })
            .transpose()?;
        let id = SessionId::new(uuid::Uuid::new_v4().to_string())
            .map_err(|_| reject("EXECUTION_FAILED", "Unable to create session"))?;
        let session = id.as_str().to_owned();
        let workflow = validated
            .workflow
            .definition
            .authored()
            .id
            .as_str()
            .to_owned();
        let lock = if self.locks.is_some() {
            Some(self.acquire_lock(&session).await?)
        } else {
            None
        };
        let mut witness = json!({
            "definition": trusted.definition.authored(),
            "payloads": trusted.payloads,
            "instance": input.instance_identity,
            "maxSteps": max_steps,
            "maxLoopIterations": trusted.max_loop_iterations,
        });
        if let Some(policy) = &stall_recovery {
            witness["stallRecovery"] = json!({"input": policy, "effective": effective_stall});
        }
        if self.local_routes {
            witness["localRoutes"] = json!(true);
        }
        let mut metadata = json!({"_nokoRecoveryWitness": witness});
        if stall_recovery.is_some() {
            metadata["_nokoStallOverrideVersion"] = json!(1);
        }
        let cancel = CancellationToken::new();
        let (completion_tx, completion) = watch::channel(false);
        self.runs
            .lock()
            .map_err(|_| reject("EXECUTION_FAILED", "Execution registry unavailable"))?
            .insert(
                session.clone(),
                LiveRun {
                    owner: principal.id.clone(),
                    workflow,
                    cancel: cancel.clone(),
                    completion,
                },
            );
        let _guard = LiveGuard {
            runs: self.runs.clone(),
            id: session.clone(),
        };
        let store = self.store.clone();
        let clock = self.clock.clone();
        let owner = principal.id.clone();
        let task = tokio::spawn(async move {
            let _guard = _guard;
            let _lock = lock;
            let store = OwnedStore {
                store: &store,
                id: id.clone(),
                owner: &owner,
                name: &trusted.name,
                created: Mutex::new(false),
            };
            let context = ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            };
            let request = PreflightRequest {
                definition: trusted.definition,
                payloads: &trusted.payloads,
                fresh: true,
                resume: false,
                rerun: false,
                max_steps,
                max_loop_iterations: trusted.max_loop_iterations,
                stall_recovery: stall_recovery.as_ref(),
                supports_live_cross_workflow: false,
            };
            let runtime = SequentialRun {
                store: &store,
                clock,
                driver: &driver,
                observers: &[],
                cancel,
            };
            let result = runner
                .run_sequential_with_initial_state_published(
                    request,
                    &context,
                    id,
                    &runtime,
                    (variables, metadata),
                    &store,
                )
                .await;
            let _ = completion_tx.send(true);
            result
        });
        let snapshot = task
            .await
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?
            .map_err(|_| reject("EXECUTION_FAILED", "Workflow execution failed"))?;
        let status = match snapshot.status {
            SessionStatus::Completed => "completed",
            SessionStatus::Cancelled => "cancelled",
            SessionStatus::Failed => "failed",
            _ => "running",
        };
        Ok(ExecuteWorkflowPayload {
            workflow_execution_id: session.clone(),
            session_id: session,
            status: status.into(),
            exit_code: i32::from(snapshot.status != SessionStatus::Completed),
        })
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
