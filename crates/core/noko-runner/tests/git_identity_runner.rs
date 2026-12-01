#![cfg(unix)]
use noko_clock::FakeClock;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ExecutionId, GitAttemptRecord,
    GitAttemptRequest, GitDisposition, GitFinalizationReceipt, GitFinalizationStore,
    GitFinalizeOutcome, GitLineageError, MemStore, NodeOutcome, PluginAuthoredContext,
    PluginDispatchContext, PluginExecutionRequest, PluginExecutor, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStore, StepExecution, StoreError,
};
use noko_store_sqlite::{SqliteStore, attempt_proof, schema};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowDefinition},
    plugin::AuthorizedPluginTarget,
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

struct OwnerStore(SqliteStore);
impl SessionStore for OwnerStore {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn git_finalization_store(&self) -> Option<&dyn GitFinalizationStore> {
        Some(self)
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.0.load(id)
    }
    fn save(&self, snap: &SessionSnapshot) -> Result<(), StoreError> {
        match self.0.load(&snap.session_id) {
            Err(StoreError::NotFound) => self.0.create_owned_snapshot(snap, "owner", "workflow"),
            _ => self.0.save(snap),
        }
    }
}
impl GitFinalizationStore for OwnerStore {
    fn stage_git_attempt(
        &self,
        r: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.0.stage_git_attempt(r, "owner")
    }
    fn git_attempt_for_reentry(
        &self,
        r: &GitAttemptRequest,
    ) -> Result<GitAttemptRecord, GitLineageError> {
        self.0.git_attempt_for_reentry(r, "owner")
    }
    fn settle_git_attempt(
        &self,
        r: &GitAttemptRecord,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        d: &GitDisposition,
    ) -> Result<(), GitLineageError> {
        self.0.settle_git_attempt(r, "owner", expected, next, d)
    }
    fn git_finalization_receipts(
        &self,
        id: &SessionId,
    ) -> Result<Vec<GitFinalizationReceipt>, GitLineageError> {
        self.0.git_finalization_receipts(id, "owner")
    }
}
fn open(root: &tempfile::TempDir) -> OwnerStore {
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    OwnerStore(SqliteStore::from_database(
        schema::open(&root.path().canonicalize().unwrap()).unwrap(),
    ))
}
#[derive(Clone, Copy)]
enum Mode {
    Good,
    Bogus,
    Pending,
    Replay,
}
struct Fixture {
    records: Mutex<Vec<GitAttemptRecord>>,
    store: Option<Arc<OwnerStore>>,
    mode: Mode,
    entered: tokio::sync::Notify,
}
impl PluginExecutor for Fixture {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        panic!("ordinary executor called")
    }
    fn execute_git_finalization<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
        _: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            let identity = context.execution_identity.unwrap();
            assert_eq!(identity.step_execution_id, record.binding.execution_id);
            assert_eq!(identity.attempt.get(), record.ordinal);
            assert_eq!(identity.predecessors, record.predecessors);
            let store = self.store.as_ref().unwrap();
            assert_eq!(
                store.git_attempt_for_reentry(&record.binding).unwrap(),
                *record
            );
            assert!(store.stage_git_attempt(&record.binding).is_err());
            let mut bogus = record.binding.clone();
            bogus.step_id = "bogus".into();
            assert!(store.stage_git_attempt(&bogus).is_err());
            self.records.lock().unwrap().push(record.clone());
            self.entered.notify_one();
            if matches!(self.mode, Mode::Pending) {
                std::future::pending().await
            } else {
                Ok(GitFinalizeOutcome {
                    output: json!({"ok":true}),
                    disposition: {
                        let receipt = GitFinalizationReceipt {
                            route: record.binding.route,
                            journal_key: "journal".into(),
                            journal_digest: if matches!(self.mode, Mode::Bogus) {
                                "bogus".into()
                            } else {
                                "a".repeat(64)
                            },
                            operation_token: "private-token".into(),
                            candidate: "candidate".into(),
                            branch: "branch".into(),
                            remote_ref: None,
                            already_committed: matches!(self.mode, Mode::Replay),
                            binding_execution_id: record.predecessors.first().cloned(),
                        };
                        if matches!(self.mode, Mode::Replay) {
                            GitDisposition::Replayed {
                                receipt,
                                from: record.predecessors[0].clone(),
                            }
                        } else {
                            GitDisposition::Committed { receipt }
                        }
                    },
                })
            }
        })
    }
}
impl AttachmentProjector for Fixture {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Fixture {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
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
impl StepExecutionDriver for Fixture {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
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
fn request<'a>(payloads: &'a NodePayloads, route: &str) -> PreflightRequest<'a> {
    PreflightRequest { definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"plugin", "pluginId":route}], "steps":[{"id":"step", "nodeId":"n"}]})).unwrap()).unwrap(), payloads, fresh:true, resume:false, rerun:false, max_steps:Some(1), max_loop_iterations:0, stall_recovery:None, supports_live_cross_workflow:false }
}
fn driver(
    fixture: Arc<Fixture>,
    clock: Arc<FakeClock>,
    payloads: &NodePayloads,
    context: &ValidationContext<'_>,
) -> DispatchDriver {
    let workflow = Arc::new(
        WorkflowRunner::default()
            .prepare(request(payloads, "noko/git-commit"), context)
            .unwrap()
            .workflow,
    );
    DispatchDriver {
        workflow,
        nodes: BTreeMap::from([(
            NodeId::new("n").unwrap(),
            DispatchNode::Plugin {
                input: json!({}),
                attachments: vec![],
            },
        )]),
        monitored: fixture.clone(),
        output: fixture.clone(),
        clock,
        plugin_resolver: None,
        plugin_executor: Some(fixture.clone()),
        projector: fixture,
        distributed: None,
    }
}
#[tokio::test]
async fn durable_git_is_staged_once_and_settled_with_snapshot() {
    for mode in [Mode::Good, Mode::Bogus, Mode::Pending] {
        let root = tempfile::tempdir().unwrap();
        let store = Arc::new(open(&root));
        let fixture = Arc::new(Fixture {
            records: Mutex::new(vec![]),
            store: Some(store.clone()),
            mode,
            entered: tokio::sync::Notify::new(),
        });
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog {
            allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let driver = driver(fixture.clone(), clock.clone(), &payloads, &context);
        let runtime = SequentialRun {
            store: store.as_ref(),
            clock,
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let session = SessionId::new("owned-run").unwrap();
        {
            let runner = WorkflowRunner::default();
            let run = runner.run_sequential(
                request(&payloads, "noko/git-commit"),
                &context,
                session.clone(),
                &runtime,
            );
            tokio::pin!(run);
            tokio::select! {
                result = &mut run => match mode { Mode::Good => { result.unwrap(); }, Mode::Bogus => assert!(result.is_err()), Mode::Pending => panic!("pending executor returned"), Mode::Replay => unreachable!() },
                () = fixture.entered.notified(), if matches!(mode, Mode::Pending) => {},
            }
        }
        let record = fixture.records.lock().unwrap()[0].clone();
        assert_eq!(record.ordinal, 1);
        assert!(record.predecessors.is_empty());
        let snapshot = store.load(&session).unwrap();
        assert_eq!(
            snapshot.executions[0].accepted_output.is_some(),
            matches!(mode, Mode::Good)
        );
        assert_eq!(
            store.git_finalization_receipts(&session).unwrap().len(),
            usize::from(matches!(mode, Mode::Good))
        );
        assert_eq!(
            store
                .0
                .immediate_transaction(|tx| attempt_proof::require_settled(tx, &session, "owner"))
                .is_ok(),
            matches!(mode, Mode::Good)
        );
        assert!(store.stage_git_attempt(&record.binding).is_err());
        let reopened = open(&root);
        let reopened_snapshot = reopened.load(&session).unwrap();
        assert_eq!(
            reopened_snapshot.executions[0].accepted_output.is_some(),
            matches!(mode, Mode::Good)
        );
        assert_eq!(
            reopened.git_finalization_receipts(&session).unwrap().len(),
            usize::from(matches!(mode, Mode::Good))
        );
        assert_eq!(
            reopened
                .0
                .immediate_transaction(|tx| attempt_proof::require_settled(tx, &session, "owner"))
                .is_ok(),
            matches!(mode, Mode::Good)
        );
    }
}
#[tokio::test]
async fn local_store_rejects_git_without_dispatch() {
    let fixture = Arc::new(Fixture {
        records: Mutex::new(vec![]),
        store: None,
        mode: Mode::Good,
        entered: tokio::sync::Notify::new(),
    });
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog {
        allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
    };
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let driver = driver(fixture.clone(), clock.clone(), &payloads, &context);
    let store = MemStore::new();
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    assert!(
        WorkflowRunner::default()
            .run_sequential(
                request(&payloads, "noko/git-commit"),
                &context,
                SessionId::new("local").unwrap(),
                &runtime
            )
            .await
            .is_err()
    );
    assert!(fixture.records.lock().unwrap().is_empty());
}

#[tokio::test]
async fn interrupted_reopen_reenters_exact_execution_and_replacement_uses_table_lineage() {
    for replacement in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let store = Arc::new(open(&root));
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog {
            allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let pending = Arc::new(Fixture {
            records: Mutex::new(vec![]),
            store: Some(store.clone()),
            mode: Mode::Pending,
            entered: tokio::sync::Notify::new(),
        });
        let first_driver = driver(pending.clone(), clock.clone(), &payloads, &context);
        let session = SessionId::new("interrupted").unwrap();
        let runtime = SequentialRun {
            store: store.as_ref(),
            clock: clock.clone(),
            driver: &first_driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        {
            let runner = WorkflowRunner::default();
            let run = runner.run_sequential(
                request(&payloads, "noko/git-commit"),
                &context,
                session.clone(),
                &runtime,
            );
            tokio::pin!(run);
            tokio::select! { result = &mut run => panic!("unexpected result: {result:?}"), () = pending.entered.notified() => {} }
        }
        let original = pending.records.lock().unwrap()[0].clone();
        assert!(
            store
                .0
                .git_attempt_for_reentry(&original.binding, "foreign")
                .is_err()
        );
        if replacement {
            let before = store.load(&session).unwrap();
            let mut after = before.clone();
            after.executions[0].status = noko_session::ExecutionStatus::Failed;
            after.executions[0].failure_kind = Some(noko_session::FailureKind::Stalled);
            after.executions[0].failure_reason = Some("stall_recovery:rerun:restart=1".into());
            store
                .settle_git_attempt(&original, &before, &after, &GitDisposition::StoppedUnknown)
                .unwrap();
        }
        drop(runtime);
        drop(first_driver);
        drop(pending);
        drop(store);
        let reopened = Arc::new(open(&root));
        let fixture = Arc::new(Fixture {
            records: Mutex::new(vec![]),
            store: Some(reopened.clone()),
            mode: if replacement {
                Mode::Replay
            } else {
                Mode::Good
            },
            entered: tokio::sync::Notify::new(),
        });
        let resumed_driver = driver(fixture.clone(), clock.clone(), &payloads, &context);
        let resumed_runtime = SequentialRun {
            store: reopened.as_ref(),
            clock,
            driver: &resumed_driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let mut resume = request(&payloads, "noko/git-commit");
        resume.fresh = false;
        resume.resume = true;
        let result = WorkflowRunner::default()
            .run_sequential(resume, &context, session.clone(), &resumed_runtime)
            .await
            .unwrap();
        let records = fixture.records.lock().unwrap();
        assert_eq!(records.len(), 1);
        if replacement {
            assert_ne!(
                records[0].binding.execution_id,
                original.binding.execution_id
            );
            assert_eq!(records[0].ordinal, 2);
            assert_eq!(records[0].chain_id, original.chain_id);
            assert_eq!(records[0].predecessors, vec![original.binding.execution_id]);
        } else {
            assert_eq!(records[0], original);
        }
        assert_eq!(
            reopened.git_finalization_receipts(&session).unwrap().len(),
            1
        );
        assert!(
            !result
                .executions
                .last()
                .unwrap()
                .accepted_output
                .as_ref()
                .unwrap()
                .to_string()
                .contains("private-token")
        );
        assert!(
            reopened
                .0
                .immediate_transaction(|tx| attempt_proof::require_settled(tx, &session, "owner"))
                .is_ok()
        );
    }
}

#[tokio::test]
async fn forged_snapshot_and_unresolved_execution_cannot_authorize_dispatch() {
    for forged_replacement in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let store = Arc::new(open(&root));
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog {
            allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let fixture = Arc::new(Fixture {
            records: Mutex::new(vec![]),
            store: Some(store.clone()),
            mode: Mode::Pending,
            entered: tokio::sync::Notify::new(),
        });
        let dispatch = driver(fixture.clone(), clock.clone(), &payloads, &context);
        let session = SessionId::new("forged").unwrap();
        let runtime = SequentialRun {
            store: store.as_ref(),
            clock,
            driver: &dispatch,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        {
            let runner = WorkflowRunner::default();
            let run = runner.run_sequential(
                request(&payloads, "noko/git-commit"),
                &context,
                session.clone(),
                &runtime,
            );
            tokio::pin!(run);
            tokio::select! { result = &mut run => panic!("unexpected result: {result:?}"), () = fixture.entered.notified() => {} }
        }
        let mut snapshot = store.load(&session).unwrap();
        snapshot.metadata = json!({"gitFinalization": {"operationToken": "forged"}});
        snapshot.executions[0].input_snapshot = json!({"stallRecovery":{"action":"rerun", "restartIndex":1, "previousExecutionId":"forged"}});
        if forged_replacement {
            snapshot.executions[0].status = noko_session::ExecutionStatus::Failed;
            snapshot.executions[0].failure_kind = Some(noko_session::FailureKind::Stalled);
            snapshot.executions[0].failure_reason = Some("stall_recovery:rerun:restart=1".into());
        } else {
            snapshot.executions[0].execution_id = ExecutionId::new("foreign-execution").unwrap();
        }
        store.save(&snapshot).unwrap();
        let mut resume = request(&payloads, "noko/git-commit");
        resume.fresh = false;
        resume.resume = true;
        assert!(
            WorkflowRunner::default()
                .run_sequential(resume, &context, session, &runtime)
                .await
                .is_err()
        );
        assert_eq!(fixture.records.lock().unwrap().len(), 1);
    }
}

struct BoundExecutor {
    fixture: Arc<Fixture>,
    digest: String,
    bases: Mutex<Vec<String>>,
}
impl PluginExecutor for BoundExecutor {
    fn git_capability_digest(
        &self,
        _: &noko_workflow::model::WorkflowId,
        target: &AuthorizedPluginTarget,
        base: &str,
    ) -> Result<Option<String>, noko_session::AdapterError> {
        assert!(
            matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "noko/git-commit")
        );
        self.bases.lock().unwrap().push(base.into());
        Ok(Some(self.digest.clone()))
    }
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fixture.execute(target, request)
    }
    fn execute_git_finalization<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        self.fixture
            .execute_git_finalization(target, request, authored, context, record)
    }
}

#[tokio::test]
async fn host_digest_is_persisted_and_drift_rejected_before_reentry_or_retry() {
    for replacement in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let store = Arc::new(open(&root));
        let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog {
            allowed: [PluginId::new("noko/git-commit").unwrap()].into(),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let fixture = Arc::new(Fixture {
            records: Mutex::new(vec![]),
            store: Some(store.clone()),
            mode: Mode::Pending,
            entered: tokio::sync::Notify::new(),
        });
        let bound = Arc::new(BoundExecutor {
            fixture: fixture.clone(),
            digest: "a".repeat(64),
            bases: Mutex::new(vec![]),
        });
        let mut dispatch = driver(fixture.clone(), clock.clone(), &payloads, &context);
        dispatch.plugin_executor = Some(bound.clone());
        let runtime = SequentialRun {
            store: store.as_ref(),
            clock: clock.clone(),
            driver: &dispatch,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let session = SessionId::new("bound-digest").unwrap();
        {
            let runner = WorkflowRunner::default();
            let run = runner.run_sequential(
                request(&payloads, "noko/git-commit"),
                &context,
                session.clone(),
                &runtime,
            );
            tokio::pin!(run);
            tokio::select! { result = &mut run => panic!("unexpected result: {result:?}"), () = fixture.entered.notified() => {} }
        }
        let original = fixture.records.lock().unwrap()[0].clone();
        assert_eq!(original.binding.capability_digest, "a".repeat(64));
        assert_eq!(
            store.git_attempt_for_reentry(&original.binding).unwrap(),
            original
        );
        {
            let bases = bound.bases.lock().unwrap();
            assert!(bases.len() >= 2);
            assert!(
                bases
                    .iter()
                    .all(|base| base == &bases[0] && base.len() == 64)
            );
        }
        if replacement {
            let before = store.load(&session).unwrap();
            let mut after = before.clone();
            after.executions[0].status = noko_session::ExecutionStatus::Failed;
            after.executions[0].failure_kind = Some(noko_session::FailureKind::Stalled);
            after.executions[0].failure_reason = Some("stall_recovery:rerun:restart=1".into());
            store
                .settle_git_attempt(&original, &before, &after, &GitDisposition::StoppedUnknown)
                .unwrap();
        }
        let changed = Arc::new(BoundExecutor {
            fixture: fixture.clone(),
            digest: "b".repeat(64),
            bases: Mutex::new(vec![]),
        });
        let mut resumed_driver = driver(fixture.clone(), clock.clone(), &payloads, &context);
        resumed_driver.plugin_executor = Some(changed);
        let resumed_runtime = SequentialRun {
            store: store.as_ref(),
            clock,
            driver: &resumed_driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let mut resume = request(&payloads, "noko/git-commit");
        resume.fresh = false;
        resume.resume = true;
        assert!(
            WorkflowRunner::default()
                .run_sequential(resume, &context, session, &resumed_runtime)
                .await
                .is_err()
        );
        assert_eq!(fixture.records.lock().unwrap().len(), 1);
    }
}
