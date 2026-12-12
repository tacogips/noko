//! Connect a single authorized runtime attempt to a sequential runner.

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};

use noko_clock::Clock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, SequentialRunError, StepExecutionDriver},
    },
};
use noko_session::{
    RunEndObserver, RunEvent, SessionId, SessionSnapshot, SessionStatus, SessionStore, StoreError,
};
use noko_store_sqlite::SqliteStore;
use noko_work::{ids::AttemptId, workstore::report::read_suspension_candidate};
use noko_workflow::validate::ValidationContext;
use tokio_util::sync::CancellationToken;

use super::{DirectRuntimeAttempt, HandoverErrorCode, HandoverRuntimeBinding, RuntimeAttempt};

/// A runner or evidence-publication failure. No report is authorized on publication failure.
#[derive(Debug, thiserror::Error)]
pub enum RuntimePublisherError {
    #[error("invalid runtime session")]
    InvalidSession,
    #[error("runner failed: {0}")]
    Runner(#[from] SequentialRunError),
    #[error("terminal evidence unavailable or rejected: {0:?}")]
    Evidence(HandoverErrorCode),
    #[error("handover timeout admission cannot be revalidated")]
    TimeoutAdmissionUnavailable,
    #[error("runner did not produce a terminal callback")]
    MissingCallback,
}

/// A one-use publisher bound to the SQLite store used by its runner.
pub struct RuntimeEvidencePublisher {
    attempt: RuntimeAttempt,
    binding: HandoverRuntimeBinding,
    store: Arc<SqliteStore>,
    direct_driver: Option<Arc<dyn StepExecutionDriver>>,
}

struct Observer {
    attempt: Arc<RuntimeAttempt>,
    binding: HandoverRuntimeBinding,
    session: SessionId,
    store: Arc<SqliteStore>,
    result: Mutex<Option<Result<(), HandoverErrorCode>>>,
}

struct RunningAttempt {
    attempt: Arc<RuntimeAttempt>,
    completed: bool,
}

impl Drop for RunningAttempt {
    fn drop(&mut self) {
        if self.completed {
            self.attempt.stop();
        }
    }
}

struct FencedStore<'a> {
    store: &'a SqliteStore,
    attempt: &'a RuntimeAttempt,
    binding: &'a HandoverRuntimeBinding,
    reconciled: &'a AtomicBool,
    durable: bool,
}

impl SessionStore for FencedStore<'_> {
    fn is_fanout_child(&self, snapshot: &SessionSnapshot) -> Result<bool, StoreError> {
        self.store.is_fanout_child(snapshot)
    }
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        if self.durable {
            noko_session::ExecutionPersistence::Durable
        } else {
            noko_session::ExecutionPersistence::Local
        }
    }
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
        let reconciled = self
            .attempt
            .save_fenced(self.binding, self.store, snapshot, None)?;
        if reconciled {
            self.reconciled.store(true, Ordering::Release);
        }
        Ok(())
    }
}
impl FencedStore<'_> {
    fn save_review(
        &self,
        snapshot: &SessionSnapshot,
        publication: &noko_store_sqlite::session::ReviewPublication<'_>,
    ) -> Result<(), StoreError> {
        let reconciled =
            self.attempt
                .save_fenced(self.binding, self.store, snapshot, Some(publication))?;
        if reconciled {
            self.reconciled.store(true, Ordering::Release);
        }
        Ok(())
    }
}
impl noko_session::ReviewPublisher for FencedStore<'_> {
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

impl Observer {
    /// `None` when the attempt's session has not ended.
    fn publish(&self) -> Result<Option<()>, HandoverErrorCode> {
        let snapshot = self
            .store
            .load(&self.session)
            .map_err(|_| HandoverErrorCode::Internal)?;
        // Callee and branch runs share this observer; their terminal events
        // arrive while the attempt's own session is still running.
        if snapshot.status == SessionStatus::Running {
            return Ok(None);
        }
        // A reported handover packet is created only after report authorization;
        // it cannot serve as evidence that this run produced a continuation.
        if snapshot.status == SessionStatus::Suspended {
            return Err(HandoverErrorCode::Conflict);
        }
        self.attempt
            .publish_bound(&self.binding, snapshot, None)
            .map(Some)
    }
}

impl RunEndObserver for Observer {
    fn on_end(&self, event: &RunEvent) {
        if !matches!(
            event,
            RunEvent::SessionCompleted | RunEvent::SessionFailed | RunEvent::SessionCancelled
        ) {
            return;
        }
        if let Ok(mut result) = self.result.lock()
            && result.is_none()
        {
            *result = self.publish().transpose();
        }
    }
}

// The capability is inserted atomically with a takeover reservation after its
// source admission is checked. Input and mutable session metadata are not proof.
fn ensure_timeout_admission(
    store: &SqliteStore,
    binding: &HandoverRuntimeBinding,
) -> Result<(), RuntimePublisherError> {
    let fence = binding.fence.to_string();
    let admitted = store.transaction(|tx| {
        let value: bool = tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM handover_no_timeout_admissions n
             JOIN work_attempts a ON a.session_id=n.session_id AND a.attempt_id=n.attempt_id AND a.task_id=n.task_id
             JOIN work_tasks t ON t.id=n.task_id AND t.fence=n.fence
             WHERE n.session_id=?1 AND n.task_id=?2 AND n.attempt_id=?3
               AND n.fence=CAST(?4 AS INTEGER) AND n.host_id=?5)",
            [binding.session_id.as_str(), binding.task_id.as_str(), binding.attempt_id.as_str(), fence.as_str(), binding.host_id.as_str()],
            |row| row.get(0),
        ).map_err(|_| StoreError::InvalidHistory("handover admission unavailable".into()))?;
        Ok(value)
    }).map_err(|_| RuntimePublisherError::TimeoutAdmissionUnavailable)?;
    admitted
        .then_some(())
        .ok_or(RuntimePublisherError::TimeoutAdmissionUnavailable)
}

impl RuntimeEvidencePublisher {
    /// Bind the capability to the runner's store and registered runtime identity.
    #[must_use]
    pub fn new(
        attempt: RuntimeAttempt,
        binding: HandoverRuntimeBinding,
        store: Arc<SqliteStore>,
    ) -> Self {
        Self {
            attempt,
            binding,
            store,
            direct_driver: None,
        }
    }

    /// Bind a host-registered direct executor to its exact runtime identity.
    #[must_use]
    pub fn new_direct(
        direct: DirectRuntimeAttempt,
        binding: HandoverRuntimeBinding,
        store: Arc<SqliteStore>,
    ) -> Self {
        Self {
            attempt: direct.attempt,
            binding,
            store,
            direct_driver: Some(direct.driver),
        }
    }

    /// Publish a currently authorized durable suspension produced by the trusted runtime.
    pub fn publish_suspension(self, clock: &dyn Clock) -> Result<(), RuntimePublisherError> {
        let unavailable = || RuntimePublisherError::Evidence(HandoverErrorCode::Unauthorized);
        let attempt_id = AttemptId::new(&self.binding.attempt_id).map_err(|_| unavailable())?;
        let candidate = self
            .store
            .transaction(|tx| {
                Ok(
                    read_suspension_candidate(tx, &attempt_id, self.binding.fence, clock.now())
                        .ok()
                        .flatten(),
                )
            })
            .map_err(|_| unavailable())?
            .ok_or_else(unavailable)?;
        self.attempt
            .publish_bound(&self.binding, candidate.0, Some(candidate.1))
            .map_err(RuntimePublisherError::Evidence)
    }

    /// Execute the runner and publish only its committed terminal event's persisted snapshot.
    pub async fn run(
        self,
        runner: &WorkflowRunner,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        clock: Arc<dyn Clock>,
        driver: &dyn StepExecutionDriver,
        cancel: CancellationToken,
    ) -> Result<SessionSnapshot, RuntimePublisherError> {
        self.run_inner(
            runner, request, validation, clock, driver, cancel, None, None,
        )
        .await
    }

    /// Execute with a live lease credential and persist requested continuations at drained boundaries.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_suspendable(
        self,
        runner: &WorkflowRunner,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        clock: Arc<dyn Clock>,
        driver: &dyn StepExecutionDriver,
        cancel: CancellationToken,
        credential: zeroize::Zeroizing<Vec<u8>>,
    ) -> Result<SessionSnapshot, RuntimePublisherError> {
        self.run_inner(
            runner,
            request,
            validation,
            clock,
            driver,
            cancel,
            Some(credential),
            None,
        )
        .await
    }

    /// Run an admitted Work attempt under its durable session generation.
    /// The owner and generation are host authority, never GraphQL inputs.
    #[allow(clippy::too_many_arguments)]
    pub async fn run_claimed_suspendable(
        self,
        runner: &WorkflowRunner,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        clock: Arc<dyn Clock>,
        driver: &dyn StepExecutionDriver,
        cancel: CancellationToken,
        credential: zeroize::Zeroizing<Vec<u8>>,
        owner: &str,
        generation: &str,
    ) -> Result<SessionSnapshot, RuntimePublisherError> {
        self.run_inner(
            runner,
            request,
            validation,
            clock,
            driver,
            cancel,
            Some(credential),
            Some((owner, generation)),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_inner(
        self,
        runner: &WorkflowRunner,
        request: PreflightRequest<'_>,
        validation: &ValidationContext<'_>,
        clock: Arc<dyn Clock>,
        driver: &dyn StepExecutionDriver,
        cancel: CancellationToken,
        credential: Option<zeroize::Zeroizing<Vec<u8>>>,
        claim_authority: Option<(&str, &str)>,
    ) -> Result<SessionSnapshot, RuntimePublisherError> {
        let needs_attempt_check = credential.is_none();
        let needs_timeout_check = self.direct_driver.is_none() && claim_authority.is_none();
        let store = Arc::clone(&self.store);
        let binding = self.binding.clone();
        crate::offload::offload(|| RuntimePublisherError::Evidence(HandoverErrorCode::Internal), move || {
        if needs_attempt_check {
            let allowed = store.transaction(|tx| {
                tx.connection().query_row(
                    "SELECT NOT EXISTS(SELECT 1 FROM work_attempts a WHERE a.attempt_id=?1 AND (json_extract(a.payload_json, '$.entry.kind')='takeover' OR EXISTS(SELECT 1 FROM work_handover_requests r WHERE r.session_id=a.session_id AND r.consumed=0)))",
                    [&binding.attempt_id],
                    |row| row.get::<_, bool>(0),
                ).map_err(|_| StoreError::Backend("handover admission unavailable".into()))
            }).map_err(|_| RuntimePublisherError::Evidence(HandoverErrorCode::Unauthorized))?;
            if !allowed {
                return Err(RuntimePublisherError::Evidence(
                    HandoverErrorCode::Unauthorized,
                ));
            }
        }
        if needs_timeout_check {
            ensure_timeout_admission(&store, &binding)?;
        }
            Ok(())
        }).await?;
        let driver = self.direct_driver.as_deref().unwrap_or(driver);
        let session = SessionId::new(&self.binding.session_id)
            .map_err(|_| RuntimePublisherError::InvalidSession)?;
        self.attempt
            .start(&self.binding, cancel.clone())
            .map_err(RuntimePublisherError::Evidence)?;
        let attempt = Arc::new(self.attempt);
        let mut running = RunningAttempt {
            attempt: attempt.clone(),
            completed: false,
        };
        let observer = Arc::new(Observer {
            attempt: attempt.clone(),
            binding: self.binding,
            session: session.clone(),
            store: self.store.clone(),
            result: Mutex::new(None),
        });
        let observers: Vec<Arc<dyn RunEndObserver>> = vec![observer.clone()];
        let reconciled = AtomicBool::new(false);
        let fenced_store = FencedStore {
            store: self.store.as_ref(),
            attempt: &attempt,
            binding: &observer.binding,
            reconciled: &reconciled,
            durable: claim_authority.is_some(),
        };
        let graph = noko_workflow::model::WorkflowGraph {
            steps: request
                .definition
                .steps()
                .iter()
                .map(|step| step.id.clone())
                .collect(),
            transitions: request.definition.transitions().to_vec(),
        };
        let runtime = SequentialRun {
            store: &fenced_store,
            clock: clock.clone(),
            driver,
            observers: &observers,
            cancel,
            default_step_timeout_ms: None,
        };
        let workflow_evidence = serde_json::json!({"workflow": request.definition.authored(), "payloads": request.payloads});
        let outcome = if let Some(credential) = credential.as_ref() {
            let boundary = super::suspension::WorkBoundary {
                attempt: &attempt,
                binding: &observer.binding,
                store: &self.store,
                credential,
                graph: &graph,
                clock: clock.as_ref(),
                claim: claim_authority,
                workflow_evidence: claim_authority.map(|_| &workflow_evidence),
            };
            let continuation = boundary.continuation().map_err(SequentialRunError::Store)?;
            if let Some((owner, generation)) = claim_authority {
                let claim = super::claimed::GatedClaim {
                    store: &self.store,
                    attempt: &attempt,
                    binding: &observer.binding,
                    owner,
                    generation,
                    child: None,
                };
                if let Some(initial) = &continuation {
                    runner
                        .run_sequential_claimed_continuation(
                            request,
                            validation,
                            session,
                            &runtime,
                            &fenced_store,
                            noko_runner::runner::execution::ContinuationRun {
                                initial,
                                boundary: Some(&boundary),
                            },
                            &claim,
                        )
                        .await
                } else {
                    let mut snapshot = self
                        .store
                        .load(&session)
                        .map_err(SequentialRunError::Store)?;
                    let admitted = self.store.transaction(|tx| {
                        let credential_digest = noko_work::workstore::lease::credential_digest(credential);
                        // Admissions are stored with sorted keys; compare the same bytes.
                        let mut evidence = workflow_evidence.clone();
                        evidence.sort_all_objects();
                        let evidence = evidence.to_string();
                        let fence = observer.binding.fence.to_string();
                        let now = clock.now().to_rfc3339();
                        let valid: bool = tx.connection().query_row(
                            "SELECT EXISTS(SELECT 1 FROM workflow_execution_admissions d JOIN workflow_execution_owners o ON o.session_id=d.session_id JOIN workflow_session_claims c ON c.session_id=o.session_id AND c.owner=o.owner JOIN work_attempts a ON a.session_id=o.session_id JOIN work_tasks t ON t.id=a.task_id JOIN work_leases l ON l.session_id=a.session_id JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE o.session_id=?1 AND o.owner=?2 AND c.generation=?3 AND c.phase='reserved' AND a.task_id=?4 AND a.attempt_id=?5 AND t.fence=CAST(?6 AS INTEGER) AND l.fence=CAST(?6 AS INTEGER) AND l.state='active' AND l.credential_digest=?7 AND julianday(l.expires_at)>julianday(?8) AND json_extract(e.payload_json,'$.hostId')=?9 AND json_extract(d.admission_json,'$.kind')='workStart' AND json_extract(d.admission_json,'$.taskId')=?4 AND json_extract(d.admission_json,'$.attemptId')=?5 AND json_extract(d.admission_json,'$.hostId')=?9 AND json_extract(d.admission_json,'$.claimGeneration')=?3 AND o.workflow_name=?10 AND json_extract(d.admission_json,'$.workflowEvidence')=json(?11) AND json_extract(d.admission_json,'$.fence')=CAST(?6 AS INTEGER) AND json_extract(d.admission_json,'$.sessionId')=?1 AND json_extract(d.admission_json,'$.leaseCredentialDigest')=?7 AND a.state='running' AND a.launch_phase='nodeStarted')",
                            [session.as_str(), owner, generation, &observer.binding.task_id, &observer.binding.attempt_id, &fence, &credential_digest, &now, &observer.binding.host_id, request.definition.authored().id.as_str(), &evidence], |row| row.get(0),
                        ).map_err(|_| StoreError::InvocationConflict)?;
                        if valid {
                            let current = noko_store_sqlite::session::load(tx, &session)?;
                            if current != snapshot || snapshot.metadata != serde_json::json!({}) || snapshot.variables != serde_json::json!({}) {
                                return Err(StoreError::InvocationConflict);
                            }
                            snapshot.metadata = serde_json::json!({"_nokoWorkDefaultTimeout": {"version":1,"mode":"none"}});
                            noko_store_sqlite::session::save(tx, &snapshot)?;
                        }
                        Ok(valid)
                    }).map_err(SequentialRunError::Store)?;
                    if !admitted {
                        return Err(RuntimePublisherError::Evidence(
                            HandoverErrorCode::Unauthorized,
                        ));
                    }
                    runner
                        .run_sequential_claimed_fresh_suspendable(
                            request,
                            validation,
                            snapshot,
                            &runtime,
                            &fenced_store,
                            &claim,
                            &boundary,
                        )
                        .await
                }
            } else if let Some(initial) = &continuation {
                runner
                    .run_sequential_published_continuation(
                        request,
                        validation,
                        session,
                        &runtime,
                        &fenced_store,
                        noko_runner::runner::execution::ContinuationRun {
                            initial,
                            boundary: Some(&boundary),
                        },
                    )
                    .await
            } else {
                runner
                    .run_sequential_published_suspendable(
                        request,
                        validation,
                        session,
                        &runtime,
                        &fenced_store,
                        &boundary,
                    )
                    .await
            }
        } else {
            runner
                .run_sequential_published(request, validation, session, &runtime, &fenced_store)
                .await
        };
        if let Ok(snapshot) = &outcome
            && snapshot.status == SessionStatus::Suspended
        {
            let attempt_id = AttemptId::new(&observer.binding.attempt_id)
                .map_err(|_| RuntimePublisherError::Evidence(HandoverErrorCode::Unauthorized))?;
            let candidate = self
                .store
                .transaction(|tx| {
                    read_suspension_candidate(tx, &attempt_id, observer.binding.fence, clock.now())
                        .map_err(|_| StoreError::Backend("suspension candidate unavailable".into()))
                })
                .map_err(|_| RuntimePublisherError::Evidence(HandoverErrorCode::Unauthorized))?
                .ok_or(RuntimePublisherError::Evidence(
                    HandoverErrorCode::Unauthorized,
                ))?;
            attempt
                .publish_bound(&observer.binding, candidate.0, Some(candidate.1))
                .map_err(RuntimePublisherError::Evidence)?;
            running.completed = true;
            return outcome.map_err(RuntimePublisherError::Runner);
        }
        // An error can mean the worker survived an unverified teardown. Retain
        // the runtime ownership in that case instead of declaring it settled.
        running.completed = outcome.is_ok();
        let published = observer
            .result
            .lock()
            .map_err(|_| RuntimePublisherError::Evidence(HandoverErrorCode::Internal))?
            .take();
        match published {
            Some(Err(error)) => Err(RuntimePublisherError::Evidence(error)),
            Some(Ok(())) if reconciled.load(Ordering::Acquire) => {
                outcome.map_err(RuntimePublisherError::Runner)?;
                self.store.load(&observer.session).map_err(|error| {
                    RuntimePublisherError::Runner(SequentialRunError::Store(error))
                })
            }
            Some(Ok(())) => outcome.map_err(RuntimePublisherError::Runner),
            None => match outcome {
                Err(error) => Err(RuntimePublisherError::Runner(error)),
                Ok(_) => Err(RuntimePublisherError::MissingCallback),
            },
        }
    }
}

#[cfg(all(test, unix))]
mod review_tests {
    use super::*;
    use crate::handover::{HandoverPlacement, HandoverPrincipalPolicy, RuntimeHandoverHost};
    use noko_clock::SystemClock;
    use noko_session::{
        AcceptedReviewReceipt, ExecutionId, ExecutionStatus, ReviewPublisher, StepExecution,
    };
    use noko_workflow::model::{NodeId, StepId, WorkflowId};
    use std::{num::NonZeroUsize, os::unix::fs::PermissionsExt};

    #[tokio::test]
    async fn cancellation_at_final_review_publication_wins_host_gate() {
        use crate::{handover::HandoverHost, registry::RegistryPrincipal};
        use noko_runner::{
            preflight::PreflightRequest,
            runner::{
                dispatch::MonitoredOutput,
                execution::{StagedStepOutput, StepFailure, StepPublication},
                local_routes::LocalRoutePublisher,
            },
        };
        use noko_work::{
            attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
            enums::{AttemptState, LaunchPhase, TaskState},
            ids::{AttemptId, IntentId, TaskId},
            model::{TaskPlan, WorkflowReference},
            task::Task,
            workstore::schema,
        };
        use noko_workflow::{
            model::WorkflowDefinition,
            validate::{
                DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext,
            },
        };
        use std::{future::Future, pin::Pin};

        struct CancelAtPublish {
            route: LocalRoutePublisher,
            host: Arc<RuntimeHandoverHost>,
            store: Arc<SqliteStore>,
            root: std::path::PathBuf,
            binding: HandoverRuntimeBinding,
        }
        impl StepExecutionDriver for CancelAtPublish {
            fn execute_and_validate<'a>(
                &'a self,
                step: &'a ValidatedStep,
                snapshot: &'a SessionSnapshot,
                _: &'a ExecutionId,
                _: CancellationToken,
            ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
            {
                Box::pin(async move {
                    self.route.validate_in_session(
                        step,
                        snapshot,
                        serde_json::json!({"findings":[]}),
                    )
                })
            }
            fn publish(
                &self,
                step: &ValidatedStep,
                snapshot: &SessionSnapshot,
                execution: &StepExecution,
            ) -> Result<Option<StepId>, String> {
                self.route.publish(step, snapshot, execution)
            }
            fn publish_step(
                &self,
                step: &ValidatedStep,
                snapshot: &SessionSnapshot,
                execution: &StepExecution,
            ) -> Result<StepPublication, String> {
                let now = SystemClock.now();
                let request = noko_work::workstore::request::HandoverRequest {
                    request_id: "cancel".into(),
                    task_id: "task".into(),
                    attempt_id: "attempt".into(),
                    reason: "test".into(),
                    immediate: true,
                    target: None,
                    sinks: vec![],
                    requested_at: now,
                    authored_envelope: None,
                };
                self.store.immediate_transaction(|tx| {
                    tx.connection().execute("INSERT INTO work_handover_requests VALUES('cancel','session',0,?1)", [serde_json::to_string(&request).unwrap()]).unwrap();
                    tx.connection().execute("INSERT INTO work_cancellations(session_id,pending,pending_handover,cancellation_kind) VALUES('session',1,1,'handover')", []).unwrap();
                    Ok(())
                }).unwrap();
                self.host
                    .deliver_cancellation(
                        &RegistryPrincipal {
                            id: "actor".into(),
                            locally_trusted: false,
                            authoring: false,
                        },
                        &self.binding,
                        "cancel",
                        &self.root,
                        now,
                    )
                    .unwrap();
                self.route.publish_step(step, snapshot, execution)
            }
        }

        let root = std::env::temp_dir().join(format!("noko-final-review-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let store = Arc::new(SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root).unwrap(),
        ));
        let now = SystemClock.now();
        let mut task = Task::new(
            TaskId::new("task").unwrap(),
            IntentId::new("intent").unwrap(),
            "test".into(),
            "test".into(),
        );
        task.state = TaskState::Running;
        task.fence = 1;
        task.plan = Some(TaskPlan::Workflow {
            workflow: WorkflowReference {
                name: "workflow".into(),
                scope: None,
                workflow_definition_dir: None,
            },
        });
        let attempt = Attempt {
            id: AttemptId::new("attempt").unwrap(),
            task_id: task.id.clone(),
            generation: 1,
            session_id: "session".into(),
            entry: AttemptEntry::Start,
            lineage: None,
            isolation: None,
            state: AttemptState::Running,
            outcome: None,
            launch: Some(AttemptLaunchMetadata {
                phase: LaunchPhase::NodeStarted,
                token_digest: String::new(),
                reserved_at: now,
                authorized_at: Some(now),
                node_started_at: Some(now),
                updated_at: now,
            }),
            judged_attempt_id: None,
            takeover_lineage: None,
            superseded_by_fence: None,
        };
        store.immediate_transaction(|tx| {
            schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
            let conn = tx.connection();
            conn.execute("INSERT INTO work_intents VALUES('intent','{}')", []).unwrap();
            conn.execute("INSERT INTO work_tasks VALUES('task','intent',1,1,'running',?1)", [serde_json::to_string(&task).unwrap()]).unwrap();
            conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('session','attempt','task','running',1,'nodeStarted',?1)", [serde_json::to_string(&attempt).unwrap()]).unwrap();
            conn.execute("INSERT INTO work_leases VALUES('session',1,'active','digest','2999-01-01T00:00:00Z')", []).unwrap();
            conn.execute("INSERT INTO work_evidence VALUES('evidence-placement-attempt','task','session',?1)", [serde_json::json!({"kind":"placement","hostId":"host"}).to_string()]).unwrap();
            Ok(())
        }).unwrap();
        let host = Arc::new(
            RuntimeHandoverHost::new(
                vec![HandoverPrincipalPolicy {
                    principal_id: "actor".into(),
                    tasks: ["task".to_owned()].into_iter().collect(),
                    placement: HandoverPlacement {
                        host_id: "host".into(),
                        traits: vec![],
                        backend: None,
                        model: None,
                    },
                }],
                NonZeroUsize::new(2).unwrap(),
                NonZeroUsize::new(100000).unwrap(),
            )
            .unwrap(),
        );
        let binding = HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: "attempt".into(),
            session_id: "session".into(),
            fence: 1,
            host_id: "host".into(),
        };
        let definition = WorkflowDefinition::materialize(serde_json::from_value(serde_json::json!({"id":"workflow", "nodes":[{"id":"review","kind":"projection"}], "loop":{"gates":[{"id":"gate","stepId":"review"}]}})).unwrap()).unwrap();
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let validated = DefaultValidator
            .validate_with_payloads(definition.clone(), &payloads, &context)
            .unwrap();
        let driver = Arc::new(CancelAtPublish {
            route: LocalRoutePublisher::new(Arc::new(validated), &payloads).unwrap(),
            host,
            store: store.clone(),
            root: root.clone(),
            binding: binding.clone(),
        });
        let capability = driver
            .host
            .register_direct(binding.clone(), driver.clone())
            .unwrap();
        let request = PreflightRequest {
            definition,
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            // This fixture executes one step; an explicit step budget takes precedence.
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let result = RuntimeEvidencePublisher::new_direct(capability, binding, store.clone())
            .run(
                &WorkflowRunner::default(),
                request,
                &context,
                Arc::new(SystemClock),
                driver.as_ref(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(result.status, SessionStatus::Cancelled);
        assert_eq!(
            store
                .review_receipt(&result.session_id, &result.executions[0].execution_id)
                .unwrap(),
            None
        );
        drop(driver);
        drop(store);
        let reopened = SqliteStore::from_database(noko_store_sqlite::schema::open(&root).unwrap());
        assert_eq!(reopened.load(&result.session_id).unwrap(), result);
        assert_eq!(
            reopened
                .review_receipt(&result.session_id, &result.executions[0].execution_id)
                .unwrap(),
            None
        );
        drop(reopened);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn fenced_review_publication_uses_live_binding() {
        let root = std::env::temp_dir().join(format!("noko-review-host-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = SqliteStore::from_database(
            noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
        );
        let host = RuntimeHandoverHost::new(
            vec![HandoverPrincipalPolicy {
                principal_id: "actor".into(),
                tasks: ["task".to_owned()].into_iter().collect(),
                placement: HandoverPlacement {
                    host_id: "host".into(),
                    traits: vec![],
                    backend: None,
                    model: None,
                },
            }],
            NonZeroUsize::new(2).unwrap(),
            NonZeroUsize::new(100000).unwrap(),
        )
        .unwrap();
        let binding = HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: "attempt".into(),
            session_id: "session".into(),
            fence: 1,
            host_id: "host".into(),
        };
        let attempt = host.register(binding.clone()).unwrap();
        attempt.start(&binding, CancellationToken::new()).unwrap();
        let reconciled = AtomicBool::new(false);
        let wrapped = FencedStore {
            store: &store,
            attempt: &attempt,
            binding: &binding,
            reconciled: &reconciled,
            durable: false,
        };
        let now = SystemClock.now();
        let session = SessionId::new("session").unwrap();
        let execution = ExecutionId::new("review").unwrap();
        let snapshot = SessionSnapshot {
            session_id: session.clone(),
            root_session_id: session.clone(),
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Running,
            failure_kind: None,
            current_step_id: None,
            created_at: now,
            updated_at: now,
            executions: vec![StepExecution {
                execution_id: execution.clone(),
                step_id: StepId::new("review").unwrap(),
                node_id: NodeId::new("review").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Completed,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: serde_json::json!({}),
                accepted_output: Some(serde_json::json!({})),
                output_digest: None,
                started_at: now,
                completed_at: Some(now),
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: serde_json::json!({}),
            }],
            messages: vec![],
            variables: serde_json::json!({}),
            recovery_lineage: None,
            metadata: serde_json::json!({}),
        };
        let receipt = AcceptedReviewReceipt {
            gate_id: "gate".into(),
            workflow_digest: "workflow".into(),
            output_digest: "output".into(),
        };
        let mut wrong = binding.clone();
        wrong.fence += 1;
        let rejected = FencedStore {
            store: &store,
            attempt: &attempt,
            binding: &wrong,
            reconciled: &reconciled,
            durable: false,
        };
        assert!(
            rejected
                .save_published_review(&snapshot, &execution, &receipt)
                .is_err()
        );
        assert_eq!(store.review_receipt(&session, &execution).unwrap(), None);
        wrapped
            .save_published_review(&snapshot, &execution, &receipt)
            .unwrap();
        assert_eq!(
            store.review_receipt(&session, &execution).unwrap(),
            Some(receipt)
        );
        assert_eq!(store.load(&session).unwrap(), snapshot);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}
