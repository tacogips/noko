//! Host-owned execution of already admitted Work attempts.
//!
//! This port accepts authority from the host, never from an HTTP request. The
//! publisher revalidates the durable claim, placement, lease and exact workflow
//! evidence before it dispatches a fresh attempt.
use noko_sqlitex::turso::params;
use std::sync::Arc;

use noko_clock::Clock;
use noko_graphql::{
    execution::{ExecutionFactory, ExecutionRejection},
    handover::{
        HandoverErrorCode, HandoverRuntimeBinding, RuntimeEvidencePublisher, RuntimeHandoverHost,
        RuntimePublisherError,
    },
};
use noko_runner::{
    preflight::{PreflightError, PreflightRequest, preflight},
    runner::{
        WorkflowRunner, execution::StepExecutionDriver, fanout::external::WithExternalCallees,
    },
};
use noko_session::{SessionId, SessionSnapshot, SessionStore};
use noko_store_sqlite::SqliteStore;
use noko_workflow::validate::ValidationContext;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

mod callees;
pub use callees::{HandoverRoutes, bind_callee_handover, with_catalog_callees};
mod claimed_ports;
pub use claimed_ports::{TakeoverGrant, admit_start, prepare_takeover};
#[cfg(all(test, unix))]
#[path = "work_execution/claimed_ports_tests.rs"]
mod claimed_ports_tests;
mod handover_request;
mod preflight;
pub use preflight::admit_work_callees;
#[cfg(test)]
#[path = "work_execution/handover_request_tests.rs"]
mod handover_request_tests;
mod takeover;

/// Authority held by the host for one admitted attempt. The credential is
/// consumed by the publisher and cleared when the run finishes or is dropped.
pub struct ClaimedWorkAttempt {
    pub workflow_name: String,
    pub binding: HandoverRuntimeBinding,
    pub owner: String,
    pub generation: String,
    pub credential: Zeroizing<Vec<u8>>,
}

/// Errors from trusted catalog resolution, validation, registration or execution.
#[derive(Debug, thiserror::Error)]
pub enum WorkExecutionError {
    #[error("catalog execution rejected: {0:?}")]
    Catalog(ExecutionRejection),
    #[error("workflow validation failed: {0}")]
    Preflight(#[from] PreflightError),
    #[error("runtime registration failed: {0:?}")]
    Registration(HandoverErrorCode),
    #[error("claimed execution failed: {0}")]
    Publisher(#[from] RuntimePublisherError),
}

/// Production catalog and runtime ports for a host-owned claimed run.
pub struct ClaimedWorkExecutor {
    pub factory: Arc<dyn ExecutionFactory>,
    pub host: Arc<RuntimeHandoverHost>,
    pub store: Arc<SqliteStore>,
    pub clock: Arc<dyn Clock>,
}

impl ClaimedWorkExecutor {
    /// Resolve and validate the catalog workflow, bind its concrete driver, and
    /// execute under the admitted generation and lease. This method does not
    /// itself admit work or schedule it; its caller must own the run to completion.
    pub async fn run(
        &self,
        attempt: ClaimedWorkAttempt,
        cancel: CancellationToken,
    ) -> Result<SessionSnapshot, WorkExecutionError> {
        let workflow = self
            .factory
            .resolve(&attempt.workflow_name, None)
            .map_err(WorkExecutionError::Catalog)?;
        let context = ValidationContext {
            catalog: &workflow.catalog,
            actions: &workflow.actions,
        };
        let make_request = || PreflightRequest {
            definition: workflow.definition.clone(),
            payloads: &workflow.payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: None,
            max_loop_iterations: workflow.max_loop_iterations,
            stall_recovery: None,
            // A call needs a host callee resolver and local routes; the runner
            // refuses the run before its first step without a resolver.
            supports_live_cross_workflow: true,
        };
        let validated = preflight(make_request(), &context)?;
        let mut driver = self
            .factory
            .driver(&validated.workflow, &workflow.payloads)
            .map_err(WorkExecutionError::Catalog)?;
        let callees = self
            .factory
            .claimed_callees()
            .filter(|_| callees::calls_workflows(&validated.workflow));
        if callees.is_some() {
            driver = callees::local_driver(driver, &workflow.payloads)
                .map_err(WorkExecutionError::Catalog)?;
            driver.output = Arc::new(HandoverRoutes {
                inner: driver.output.clone(),
                claimed_only: false,
            });
        }
        let handover = |fallback| handover_request::WorkHandoverExecutor {
            fallback,
            store: self.store.clone(),
            clock: self.clock.clone(),
            binding: attempt.binding.clone(),
            owner: attempt.owner.clone(),
            generation: attempt.generation.clone(),
            credential_digest: noko_work::workstore::lease::credential_digest(&attempt.credential),
            workflow: validated.workflow.definition.authored().id.clone(),
            evidence: sorted_evidence(
                serde_json::json!({"workflow": workflow.definition.authored(), "payloads": workflow.payloads}),
            ),
        };
        // Called workflows record their requests against the same attempt.
        let root_handover = Arc::new(handover(
            Arc::new(callees::NoPlugins) as Arc<dyn noko_session::PluginExecutor>
        ));
        if let Some(fallback) = driver.plugin_executor.take() {
            driver.plugin_executor = Some(Arc::new(handover(fallback)));
        }
        let driver: Arc<dyn StepExecutionDriver> = match callees {
            Some(resolver) => Arc::new(WithExternalCallees {
                inner: driver,
                resolver,
            }),
            None => Arc::new(driver),
        };
        let capability = self
            .host
            .register(attempt.binding.clone())
            .map_err(WorkExecutionError::Registration)?;
        let session = SessionId::new(&attempt.binding.session_id).ok();
        let publisher =
            RuntimeEvidencePublisher::new(capability, attempt.binding, self.store.clone());
        let runner = WorkflowRunner::default();
        let run = publisher.run_claimed_suspendable(
            &runner,
            make_request(),
            &context,
            self.clock.clone(),
            driver.as_ref(),
            cancel,
            attempt.credential,
            &attempt.owner,
            &attempt.generation,
        );
        let result = callees::ROOT_HANDOVER.scope(root_handover, run).await;
        if let Some(session) = session
            && let Ok(snapshot) = self.store.load(&session)
            && snapshot.status.is_terminal()
        {
            self.factory.complete_session(&session);
        }
        Ok(result?)
    }
}

/// Host-only, bounded ingress for first-Start admission. It is never exposed by HTTP.
#[derive(Clone)]
pub struct WorkLauncher {
    sender: tokio::sync::mpsc::Sender<QueuedWork>,
    store: Arc<SqliteStore>,
    human_authority: Option<Arc<dyn HumanFullRerunAuthority>>,
    takeover_inflight: Arc<std::sync::Mutex<std::collections::HashSet<String>>>,
    local_host: Option<String>,
    callees: preflight::CalleeCatalog,
}

/// Host-installed authority for authenticated human decisions. Request data must not
/// construct or select this port; implementations bind decisions to the human owner.
pub trait HumanFullRerunAuthority: Send + Sync {
    /// Whether the authenticated human may make this decision for the owner.
    fn permits(&self, owner: &str, decision: &noko_work::records::Decision) -> bool;
}

struct QueuedWork {
    predecessor: Option<HandoverRuntimeBinding>,
    _takeover_guard: Option<takeover::DispatchGuard>,
    attempt: ClaimedWorkAttempt,
    result: tokio::sync::oneshot::Sender<Result<SessionSnapshot, WorkExecutionError>>,
}

/// The receiver is owned by the catalog serving lifecycle.
pub struct WorkIngress {
    receiver: tokio::sync::mpsc::Receiver<QueuedWork>,
    store: Arc<SqliteStore>,
    callees: preflight::CalleeCatalog,
}

/// Reserve bounded in-process capacity before admitting any durable work.
#[must_use]
pub fn work_channel(
    store: Arc<SqliteStore>,
    capacity: std::num::NonZeroUsize,
) -> (WorkLauncher, WorkIngress) {
    work_channel_with_human_authority(store, capacity, None)
}

/// Install a host-controlled authority port when creating the serving ingress.
#[must_use]
pub fn work_channel_with_human_authority(
    store: Arc<SqliteStore>,
    capacity: std::num::NonZeroUsize,
    human_authority: Option<Arc<dyn HumanFullRerunAuthority>>,
) -> (WorkLauncher, WorkIngress) {
    let (sender, receiver) = tokio::sync::mpsc::channel(capacity.get());
    let callees = preflight::CalleeCatalog::default();
    (
        WorkLauncher {
            sender,
            store: store.clone(),
            human_authority,
            takeover_inflight: Arc::default(),
            local_host: None,
            callees: callees.clone(),
        },
        WorkIngress {
            receiver,
            store,
            callees,
        },
    )
}

/// Create an ingress bound to the host identity used for trusted takeover dispatch.
#[must_use]
pub fn work_channel_for_host(
    store: Arc<SqliteStore>,
    capacity: std::num::NonZeroUsize,
    local_host: String,
) -> (WorkLauncher, WorkIngress) {
    work_channel_for_host_with_human_authority(store, capacity, local_host, None)
}

/// Bind a host identity while also installing authenticated human rerun authority.
#[must_use]
pub fn work_channel_for_host_with_human_authority(
    store: Arc<SqliteStore>,
    capacity: std::num::NonZeroUsize,
    local_host: String,
    human_authority: Option<Arc<dyn HumanFullRerunAuthority>>,
) -> (WorkLauncher, WorkIngress) {
    let (mut launcher, ingress) =
        work_channel_with_human_authority(store, capacity, human_authority);
    launcher.local_host = Some(local_host);
    (launcher, ingress)
}

/// A launch failed before its durable transaction committed.
#[derive(Debug, thiserror::Error)]
pub enum WorkAdmissionError {
    #[error("work ingress is full or closed")]
    Unavailable,
    #[error("human rerun authority denied")]
    Unauthorized,
    #[error("callee preflight failed: {0}")]
    Callees(String),
    #[error("work admission failed: {0}")]
    Admission(#[from] noko_session::StoreError),
}

impl WorkLauncher {
    /// Atomically admit a first Start after reserving queue capacity. Inputs are
    /// trusted host authority and must never be supplied by an HTTP client.
    pub fn start(
        &self,
        input: noko_work::workstore::start::StartInput<'_>,
    ) -> Result<
        tokio::sync::oneshot::Receiver<Result<SessionSnapshot, WorkExecutionError>>,
        WorkAdmissionError,
    > {
        self.admit(input, None)
    }

    /// Apply an authenticated human decision and admit its exact repeat atomically.
    pub fn human_full_rerun(
        &self,
        input: noko_work::workstore::start::StartInput<'_>,
        decision: &noko_work::records::Decision,
    ) -> Result<
        tokio::sync::oneshot::Receiver<Result<SessionSnapshot, WorkExecutionError>>,
        WorkAdmissionError,
    > {
        if decision.task_id != *input.task_id
            || decision.id != *input.decision_id
            || !matches!(
                decision.producer,
                noko_work::records::DecisionProducer::Human
            )
            || !self
                .human_authority
                .as_ref()
                .is_some_and(|authority| authority.permits(input.owner, decision))
        {
            return Err(WorkAdmissionError::Unauthorized);
        }
        self.admit(input, Some(decision))
    }

    fn admit(
        &self,
        input: noko_work::workstore::start::StartInput<'_>,
        decision: Option<&noko_work::records::Decision>,
    ) -> Result<
        tokio::sync::oneshot::Receiver<Result<SessionSnapshot, WorkExecutionError>>,
        WorkAdmissionError,
    > {
        let permit = self
            .sender
            .try_reserve()
            .map_err(|_| WorkAdmissionError::Unavailable)?;
        // Before the transaction: a refused start leaves no row and no decision.
        self.preflight_callees(
            input.snapshot.workflow_id.as_str(),
            Some(input.workflow_evidence),
        )?;
        let (attempt, predecessor) = self.store.immediate_transaction(|tx| {
            let mut predecessor = None;
            if let Some(decision) = decision {
                let owner_matches: bool = tx.connection().query_row(
                    "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN workflow_execution_admissions p ON p.session_id=a.session_id JOIN workflow_session_claims c ON c.session_id=a.session_id AND c.generation=json_extract(p.admission_json,'$.claimGeneration') WHERE a.attempt_id=?1 AND a.task_id=?2 AND c.owner=?3)",
                    params![decision.attempt_id.as_ref().map(|id| id.as_str()), input.task_id.as_str(), input.owner], |row| row.get::<_, i64>(0).map(|v| v != 0),
                ).map_err(|error| noko_session::StoreError::Backend(format!("work owner evidence: {error}")))?;
                let (session_id, fence, host_id): (String, i64, String) = tx.connection().query_row(
                    "SELECT a.session_id, json_extract(p.admission_json,'$.fence'), json_extract(p.admission_json,'$.hostId') FROM work_attempts a JOIN workflow_execution_admissions p ON p.session_id=a.session_id WHERE a.attempt_id=?1 AND a.task_id=?2",
                    params![decision.attempt_id.as_ref().map(|id| id.as_str()), input.task_id.as_str()], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                ).map_err(|error| noko_session::StoreError::Backend(format!("predecessor evidence: {error}")))?;
                predecessor = Some(HandoverRuntimeBinding { task_id: input.task_id.as_str().to_owned(), attempt_id: decision.attempt_id.as_ref().ok_or_else(|| noko_session::StoreError::Backend("missing predecessor".into()))?.as_str().to_owned(), session_id, fence: u64::try_from(fence).map_err(|_| noko_session::StoreError::Backend("invalid predecessor fence".into()))?, host_id });
                if !owner_matches { return Err(noko_session::StoreError::Backend("work owner mismatch".into())); }
                noko_work::workstore::start::apply_human_full_rerun(tx, input.expected_version, decision)
                    .map_err(|error| noko_session::StoreError::Backend(format!("human rerun decision: {error}")))?;
            }
            let admission_version = if decision.is_some() { input.expected_version.checked_add(1).ok_or_else(|| noko_session::StoreError::Backend("work version overflow".into()))? } else { input.expected_version };
            let attempt = claimed_ports::admit_in(tx, &input, admission_version, decision.is_some())?;
            Ok((attempt, predecessor))
        })?;
        let (result, receiver) = tokio::sync::oneshot::channel();
        permit.send(QueuedWork {
            predecessor,
            _takeover_guard: None,
            attempt,
            result,
        });
        Ok(receiver)
    }
}

impl WorkIngress {
    pub(crate) fn uses_store(&self, store: &Arc<SqliteStore>) -> bool {
        Arc::ptr_eq(&self.store, store)
    }

    pub(crate) async fn drive(
        mut self,
        executor: ClaimedWorkExecutor,
        shutdown: CancellationToken,
    ) {
        self.bind_callee_preflight(executor.factory.clone());
        loop {
            let work = tokio::select! {
                biased;
                () = shutdown.cancelled() => { self.receiver.close(); self.receiver.recv().await }
                work = self.receiver.recv() => work,
            };
            let Some(work) = work else { break };
            if let Some(predecessor) = &work.predecessor {
                match executor.host.retire(predecessor) {
                    Ok(()) | Err(HandoverErrorCode::Unauthorized) => {}
                    Err(error) => {
                        let _ = work
                            .result
                            .send(Err(WorkExecutionError::Registration(error)));
                        continue;
                    }
                }
            }
            let running = executor.run(work.attempt, CancellationToken::new());
            tokio::pin!(running);
            let result = tokio::select! {
                biased;
                () = shutdown.cancelled() => {
                    self.receiver.close();
                    running.await
                }
                result = &mut running => result,
            };
            let _ = work.result.send(result);
        }
    }
}

fn sorted_evidence(mut value: serde_json::Value) -> String {
    value.sort_all_objects();
    value.to_string()
}

#[cfg(all(test, unix))]
#[path = "work_execution_tests.rs"]
mod tests;

#[cfg(test)]
mod sorted_evidence_tests {
    #[test]
    fn sorted_evidence_uses_feature_off_bytes() {
        let value = serde_json::from_str(r#"{"z":3,"a":{"z":2,"a":1}}"#).unwrap();
        assert_eq!(
            super::sorted_evidence(value),
            r#"{"a":{"a":1,"z":2},"z":3}"#
        );
    }
}
