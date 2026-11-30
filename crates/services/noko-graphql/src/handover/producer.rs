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

use super::{HandoverErrorCode, HandoverRuntimeBinding, RuntimeAttempt};

/// A runner or evidence-publication failure. No report is authorized on publication failure.
#[derive(Debug, thiserror::Error)]
pub enum RuntimePublisherError {
    #[error("invalid runtime session")]
    InvalidSession,
    #[error("runner failed: {0}")]
    Runner(#[from] SequentialRunError),
    #[error("terminal evidence unavailable or rejected: {0:?}")]
    Evidence(HandoverErrorCode),
    #[error("runner did not produce a terminal callback")]
    MissingCallback,
}

/// A one-use publisher bound to the SQLite store used by its runner.
pub struct RuntimeEvidencePublisher {
    attempt: RuntimeAttempt,
    binding: HandoverRuntimeBinding,
    store: Arc<SqliteStore>,
}

struct Observer {
    attempt: Arc<RuntimeAttempt>,
    binding: HandoverRuntimeBinding,
    session: SessionId,
    store: Arc<SqliteStore>,
    result: Mutex<Option<Result<(), HandoverErrorCode>>>,
}

struct RunningAttempt(Arc<RuntimeAttempt>);

impl Drop for RunningAttempt {
    fn drop(&mut self) {
        self.0.stop();
    }
}

struct FencedStore<'a> {
    store: &'a SqliteStore,
    attempt: &'a RuntimeAttempt,
    binding: &'a HandoverRuntimeBinding,
    reconciled: &'a AtomicBool,
}

impl SessionStore for FencedStore<'_> {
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
    fn publish(&self) -> Result<(), HandoverErrorCode> {
        let snapshot = self
            .store
            .load(&self.session)
            .map_err(|_| HandoverErrorCode::Internal)?;
        // A reported handover packet is created only after report authorization;
        // it cannot serve as evidence that this run produced a continuation.
        if snapshot.status == SessionStatus::Suspended {
            return Err(HandoverErrorCode::Conflict);
        }
        self.attempt.publish_bound(&self.binding, snapshot, None)
    }
}

impl RunEndObserver for Observer {
    fn on_end(&self, event: &RunEvent) {
        if *event != RunEvent::SessionCompleted {
            return;
        }
        if let Ok(mut result) = self.result.lock()
            && result.is_none()
        {
            *result = Some(self.publish());
        }
    }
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
        let session = SessionId::new(&self.binding.session_id)
            .map_err(|_| RuntimePublisherError::InvalidSession)?;
        self.attempt
            .start(&self.binding, cancel.clone())
            .map_err(RuntimePublisherError::Evidence)?;
        let attempt = Arc::new(self.attempt);
        let _running = RunningAttempt(attempt.clone());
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
        };
        let runtime = SequentialRun {
            store: &fenced_store,
            clock,
            driver,
            observers: &observers,
            cancel,
        };
        let outcome = runner
            .run_sequential_published(request, validation, session, &runtime, &fenced_store)
            .await;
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
        let capability = host.register(binding.clone()).unwrap();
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
        let driver = CancelAtPublish {
            route: LocalRoutePublisher::new(Arc::new(validated), &payloads).unwrap(),
            host,
            store: store.clone(),
            root: root.clone(),
            binding: binding.clone(),
        };
        let request = PreflightRequest {
            definition,
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let result = RuntimeEvidencePublisher::new(capability, binding, store.clone())
            .run(
                &WorkflowRunner::default(),
                request,
                &context,
                Arc::new(SystemClock),
                &driver,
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
