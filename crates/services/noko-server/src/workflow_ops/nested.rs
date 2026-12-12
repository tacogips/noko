//! Bounded claimed child execution for host-authorized generated workflows.
use super::WorkflowOpsGrant;
use noko_registry::mutable::MutableBundle;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredDriver, MonitoredKind},
        execution::{SequentialRun, SequentialRunError, StepExecutionDriver},
    },
};
use noko_session::{
    AdapterError, InvocationKey, NestedInvocationKind, NestedInvocationPhase,
    NestedInvocationStore, NestedReservation, PluginExecutionIdentity, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StoreError,
};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
};
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, ValidatedWorkflow, ValidationContext},
};
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

const TEARDOWN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);
const BACKSTOP_GRACE: std::time::Duration = std::time::Duration::from_secs(1);

/// Host-owned construction of supervised child routes. Production must supply
/// confined adapters whose drop behavior preserves custody of unknown effects.
pub(crate) trait ChildDriverFactory: Send + Sync {
    fn build(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
        deadline: chrono::DateTime<chrono::Utc>,
        teardown_timeout: std::time::Duration,
    ) -> Result<MonitoredDriver, AdapterError>;
}

struct AbandonFence<'a> {
    store: &'a SqliteStore,
    key: &'a InvocationKey,
    cancel: CancellationToken,
    armed: bool,
}

impl Drop for AbandonFence<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.cancel.cancel();
            let _ = self
                .store
                .require_recovery(self.key, "child execution abandoned");
        }
    }
}

fn failure() -> AdapterError {
    AdapterError("nested workflow execution failed".into())
}

/// The claimed runner must enforce proof even though the underlying store's
/// general-purpose SessionStore contract defaults to local execution.
struct ChildStore<'a> {
    store: &'a SqliteStore,
    child: &'a SessionId,
}

impl SessionStore for ChildStore<'_> {
    fn is_fanout_child(&self, snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        self.store.is_fanout_child(snapshot)
    }
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }

    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        if id != self.child {
            return Err(StoreError::InvalidId);
        }
        SessionStore::load(self.store, id)
    }

    fn save(&self, _: &SessionSnapshot) -> Result<(), StoreError> {
        Err(StoreError::Backend(
            "claimed child requires claimed writes".into(),
        ))
    }
}

/// The host supplies a driver with exactly the capabilities it authorizes, and a
/// shared launch lock held across claim creation and execution.
pub(crate) struct NestedWorkflowLauncher<'a> {
    pub store: &'a SqliteStore,
    pub runner: &'a WorkflowRunner,
    /// Builds host-authorized supervised routes for the exact backend and model.
    pub driver_factory: &'a dyn ChildDriverFactory,
    pub backend: &'a str,
    pub model: &'a str,
    pub timeout: std::time::Duration,
    pub clock: Arc<dyn noko_clock::Clock>,
    pub lock: &'a tokio::sync::Mutex<()>,
    pub cancel: CancellationToken,
    pub max_steps: u64,
}
impl NestedWorkflowLauncher<'_> {
    fn check_limits(&self) -> Result<(), AdapterError> {
        if self.max_steps == 0
            || self.max_steps > 100
            || self.timeout.is_zero()
            || self.timeout > std::time::Duration::from_secs(300)
            || self.cancel.is_cancelled()
        {
            return Err(failure());
        }
        Ok(())
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, AdapterError> {
        let timeout = chrono::Duration::from_std(self.timeout).map_err(|_| failure())?;
        let deadline = self
            .clock
            .now()
            .checked_add_signed(timeout)
            .ok_or_else(failure)?;
        let driver = self
            .driver_factory
            .build(workflow, payloads, deadline, TEARDOWN_TIMEOUT)?;
        for step in &workflow.steps {
            let config = driver.nodes.get(&step.step.node_id).ok_or_else(failure)?;
            if !driver.requires_step_teardown_proof(step)
                || !matches!(
                    config.kind,
                    MonitoredKind::Agent {
                        force_read_only: true,
                        ..
                    }
                )
                || config.deadline.is_none_or(|value| value > deadline)
                || config.teardown_timeout.is_zero()
                || config.teardown_timeout > TEARDOWN_TIMEOUT
            {
                return Err(failure());
            }
        }
        Ok(driver)
    }
    pub fn authenticate(
        &self,
        owner: &str,
        workflow: &noko_workflow::model::WorkflowId,
        identity: &PluginExecutionIdentity,
    ) -> Result<(), AdapterError> {
        let (_, parent) = self
            .store
            .load_owned_snapshot(&identity.workflow_execution_id, owner)
            .map_err(|_| failure())?
            .ok_or_else(failure)?;
        if &parent.workflow_id != workflow
            || parent.status != SessionStatus::Running
            || !parent.executions.iter().any(|e| {
                e.execution_id == identity.step_execution_id
                    && e.attempt == identity.attempt.get()
                    && e.status == noko_session::ExecutionStatus::Running
            })
        {
            return Err(failure());
        }
        Ok(())
    }
    fn request<'a>(
        &self,
        definition: WorkflowDefinition,
        payloads: &'a NodePayloads,
    ) -> PreflightRequest<'a> {
        let max_loop_iterations = definition.effective_loop_limit();
        PreflightRequest {
            definition,
            payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(self.max_steps),
            max_loop_iterations,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        }
    }
    pub fn prepare(
        &self,
        definition: WorkflowDefinition,
        payloads: &NodePayloads,
        validation: &ValidationContext<'_>,
    ) -> Result<(), AdapterError> {
        self.check_limits()?;
        super::child_timeout::reject_authored_timeouts(&definition, payloads)?;
        let prepared = self
            .runner
            .prepare(self.request(definition, payloads), validation)
            .map_err(|_| failure())?;
        self.driver(&prepared.workflow, payloads)?;
        Ok(())
    }
    pub async fn run(
        &self,
        pinned: MutableBundle,
        grant: WorkflowOpsGrant,
        parent_workflow: &noko_workflow::model::WorkflowId,
        identity: &PluginExecutionIdentity,
        validation: &ValidationContext<'_>,
    ) -> Result<Value, AdapterError> {
        let _guard = self.lock.lock().await;
        self.check_limits()?;
        self.authenticate(&grant.owner, parent_workflow, identity)?;
        if !grant.allowed.is_empty()
            || grant.create.is_some()
            || grant.private.is_some()
            || self.cancel.is_cancelled()
        {
            return Err(failure());
        }
        let branch = format!("workflow-create-register-run:{}", identity.attempt);
        let key = InvocationKey::derive(
            &identity.workflow_execution_id,
            &identity.step_execution_id,
            &branch,
        );
        let child = SessionId::new(format!("nested-{}", &key.0[..32])).map_err(|_| failure())?;
        let reservation = NestedReservation {
            key: key.clone(),
            parent_session_id: identity.workflow_execution_id.clone(),
            source_step_execution_id: identity.step_execution_id.clone(),
            branch_id: branch,
            kind: NestedInvocationKind::DynamicWorkflow,
            child_session_id: child.clone(),
            metadata: json!({"originId":pinned.origin_id,"revision":pinned.definition_revision,"registryDigest":pinned.mutable_registry_digest}),
        };
        let entry = self.store.reserve(&reservation).map_err(|_| failure())?;
        if entry.reservation != reservation || entry.is_fenced() {
            return Err(failure());
        }
        if entry.phase == NestedInvocationPhase::ChildTerminal
            || entry.phase == NestedInvocationPhase::Delivered
        {
            let bytes = self
                .store
                .hydrate(&key, "terminal")
                .map_err(|_| failure())?;
            return serde_json::from_slice(&bytes).map_err(|_| failure());
        }
        self.store
            .ensure_child_allowed(&key)
            .map_err(|_| failure())?;
        if self
            .store
            .load_owned_snapshot(&child, &grant.owner)
            .map_err(|_| failure())?
            .is_some()
        {
            self.store
                .require_recovery(&key, "child execution interrupted")
                .map_err(|_| failure())?;
            return Err(failure());
        }
        let parent = self
            .store
            .load_owned_snapshot(&identity.workflow_execution_id, &grant.owner)
            .map_err(|_| failure())?
            .ok_or_else(failure)?
            .1;
        let mut definition =
            WorkflowDefinition::materialize(pinned.bundle.workflow).map_err(|_| failure())?;
        if let Some(lease) = pinned.bundle.pinned_execution {
            definition = definition.with_execution_lease(lease);
        }
        let payloads = pinned.bundle.node_payloads;
        super::child_timeout::reject_authored_timeouts(&definition, &payloads)?;
        let prepared = self
            .runner
            .prepare(self.request(definition.clone(), &payloads), validation)
            .map_err(|_| failure())?;
        let driver = self.driver(&prepared.workflow, &payloads)?;
        let now = self.clock.now();
        let snapshot = SessionSnapshot {
            session_id: child,
            root_session_id: parent.root_session_id.clone(),
            parent_session_id: Some(parent.session_id),
            workflow_id: grant.workflow_id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: prepared.workflow.steps.first().map(|s| s.step.id.clone()),
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let admission = json!({"originId":pinned.origin_id,"definitionRevision":pinned.definition_revision,"mutableRegistryDigest":pinned.mutable_registry_digest});
        let generation = format!("nested-{}", key.0);
        attempt_proof::create_claimed(
            self.store,
            &snapshot,
            &grant.owner,
            grant.workflow_id.as_str(),
            &admission,
            &generation,
        )
        .map_err(|_| failure())?;
        let child_cancel = self.cancel.child_token();
        let fence = AbandonFence {
            store: self.store,
            key: &key,
            cancel: child_cancel.clone(),
            armed: true,
        };
        let claim = ClaimedStore::bind(self.store, &snapshot, &grant.owner, &generation)
            .map_err(|_| failure())?;
        let child_store = ChildStore {
            store: self.store,
            child: &snapshot.session_id,
        };
        let runtime = SequentialRun {
            store: &child_store,
            clock: self.clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: child_cancel.clone(),
            default_step_timeout_ms: None,
        };
        let mut execution = Box::pin(self.runner.run_sequential_claimed_fresh(
            self.request(definition, &payloads),
            validation,
            snapshot.clone(),
            &runtime,
            self.store,
            &claim,
        ));
        // Declare the armed fence after the future so caller-drop persists it first.
        let mut fence = fence;
        let outcome = tokio::select! {
            result = &mut execution => Some(result),
            () = tokio::time::sleep(self.timeout + TEARDOWN_TIMEOUT + BACKSTOP_GRACE) => {
                child_cancel.cancel();
                self.store.require_recovery(&key, "child teardown unverified").map_err(|_| failure())?;
                fence.armed = false;
                None
            }
        };
        drop(execution);
        let result = match outcome {
            Some(Ok(result)) => result,
            Some(Err(SequentialRunError::Step(_))) => {
                self.store
                    .load_owned_snapshot(&snapshot.session_id, &grant.owner)
                    .map_err(|_| failure())?
                    .ok_or_else(failure)?
                    .1
            }
            Some(Err(_)) => {
                self.store
                    .require_recovery(&key, "child execution failed")
                    .map_err(|_| failure())?;
                fence.armed = false;
                return Err(failure());
            }
            None => {
                return Err(failure());
            }
        };
        if !result.status.is_terminal() {
            return Err(failure());
        }
        let receipt = json!({"sessionId":result.session_id,"status":result.status,"executions":result.executions});
        let bytes = terminal_receipt_bytes(receipt.clone()).map_err(|_| failure())?;
        self.store
            .record_child_terminal(&key, &result.root_session_id, &bytes)
            .map_err(|_| failure())?;
        fence.armed = false;
        Ok(receipt)
    }
}

fn terminal_receipt_bytes(mut receipt: Value) -> Result<Vec<u8>, serde_json::Error> {
    receipt.sort_all_objects();
    serde_json::to_vec(&receipt)
}

#[cfg(all(test, unix))]
#[path = "nested_tests.rs"]
mod tests;

#[cfg(test)]
mod terminal_receipt_tests {
    #[test]
    fn terminal_receipt_bytes_are_sorted() {
        let value = serde_json::from_str(r#"{"z":3,"a":{"z":2,"a":1}}"#).unwrap();
        assert_eq!(
            super::terminal_receipt_bytes(value).unwrap(),
            br#"{"a":{"a":1,"z":2},"z":3}"#
        );
    }
}
