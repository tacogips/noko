#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};

use noko_clock::{Clock, FakeClock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        DirectDriverRegistration, ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal,
        ExecutionProvider, ExecutionRejection, ResumeSessionInput, SqliteExecutionProvider,
        StallRecoveryInput, StallStrategyInput, TrustedWorkflow,
    },
};
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, LegacyTeardownHook, LegacyTeardownPolicy,
        MonitoredNodeAdapter, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionStatus, FailureKind,
    NodeOutcome, NodePayload, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use tokio::sync::Notify;

struct Agent {
    calls: Arc<AtomicUsize>,
    started: Arc<Notify>,
    session: Arc<Mutex<Option<String>>>,
    block_first: bool,
    verified: bool,
    stopped: Arc<AtomicBool>,
}
struct StopProof(Arc<AtomicBool>);
impl LegacyTeardownHook for StopProof {
    fn stop_and_wait<'a>(&'a self, _: &'a AttemptExecutionContext) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            if self.0.load(Ordering::SeqCst) {
                Ok(())
            } else {
                Err(AdapterError("work still running".into()))
            }
        })
    }
}
impl MonitoredNodeAdapter for Agent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        context: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.stopped.store(false, Ordering::SeqCst);
        self.calls.fetch_add(1, Ordering::SeqCst);
        *self.session.lock().unwrap() =
            Some(context.session_envelope.session_id.as_str().to_owned());
        self.started.notify_one();
        if context.step_envelope.step_id.as_str() == "first" && !self.block_first {
            return Box::pin(async { Ok(NodeOutcome { output: json!({}) }) });
        }
        Box::pin(async move {
            context.cancel.cancelled().await;
            self.stopped.store(true, Ordering::SeqCst);
            Err(AdapterError("cancelled".into()))
        })
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        if self.verified {
            LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(StopProof(self.stopped.clone())))
        } else {
            LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(StopProof(Arc::new(
                AtomicBool::new(false),
            ))))
        }
    }
}
struct Host;
impl BackendEventReceipt for Host {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!()
    }
}
impl AttachmentProjector for Host {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Host {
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
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "first").then(|| StepId::new("second").unwrap()))
    }
}
struct Factory {
    clock: Arc<FakeClock>,
    calls: Arc<AtomicUsize>,
    started: Arc<Notify>,
    session: Arc<Mutex<Option<String>>>,
    repeated: bool,
    block_first: bool,
    verified: bool,
    registered: Option<Arc<dyn noko_runner::runner::execution::StepExecutionDriver>>,
}
impl Factory {
    fn monitored(&self) -> MonitoredDriver {
        MonitoredDriver {
            nodes: BTreeMap::from([(
                NodeId::new("work").unwrap(),
                MonitoredConfig {
                    kind: MonitoredKind::Agent {
                        adapter: Arc::new(Agent {
                            calls: self.calls.clone(),
                            started: self.started.clone(),
                            session: self.session.clone(),
                            block_first: self.block_first,
                            verified: self.verified,
                            stopped: Arc::new(AtomicBool::new(false)),
                        }),
                        force_read_only: true,
                    },
                    payload: NodePayload {
                        input: json!({}),
                        tool_policy: ToolPolicy {
                            preset: ToolPolicyPreset::Default,
                        },
                    },
                    stall: resolve_stall_recovery(None, None, None, None),
                    deadline: None,
                    teardown_timeout: Duration::from_secs(1),
                },
            )]),
            clock: self.clock.clone(),
            receipt: Arc::new(Host),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Host),
        }
    }
}
impl ExecutionFactory for Factory {
    fn resolve(&self, name: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        assert_eq!(name, "trusted");
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(if self.repeated { json!({
                    "id":"fixture", "defaults":{"stallRecovery":{"checkIntervalSeconds":5,"stallThresholdSeconds":30}},
                    "nodes":[{"id":"work", "kind":"agent", "stallRecovery":{"stallThresholdSeconds":20}}],
                    "steps":[{"id":"first","nodeId":"work","stallRecovery":{"stallThresholdSeconds":10}}, {"id":"second","nodeId":"work","stallRecovery":{"stallThresholdSeconds":15}}],
                    "transitions":[{"fromStepId":"first","target":{"kind":"local","toStepId":"second"}}]
                }) } else { json!({"id":"fixture", "nodes":[{"id":"work", "kind":"agent"}]}) })
                .unwrap(),
            )
            .unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([(NodeId::new("work").unwrap(), DispatchNode::Monitored)]),
            monitored: Arc::new(self.monitored()),
            output: Arc::new(Host),
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Host),
            distributed: None,
        })
    }
    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        driver: &Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
    ) -> bool {
        self.registered
            .as_ref()
            .is_some_and(|registered| Arc::ptr_eq(registered, driver))
            && dispatch.selects_monitored_driver(step, snapshot, &dispatch.monitored)
    }
    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        Ok(self.monitored())
    }
}
fn principal(id: &str) -> Principal {
    ExecutionPrincipal::for_test(id, Scope::Operate, true)
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
        workflow_name: "trusted".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: Some(1),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: Some(StallRecoveryInput {
            enabled: Some(true),
            check_interval_seconds: Some(5),
            stall_threshold_seconds: Some(5),
            nudge_grace_seconds: None,
            strategy: Some(StallStrategyInput::Rerun),
            nudge_prompt: None,
            max_nudges: None,
            max_handover_restarts: Some(0),
            handover_prompt_template: None,
        }),
    }
}
#[tokio::test]
async fn unverified_watchdog_retains_durable_attempt_ownership() {
    let root = std::env::temp_dir().join(format!("noko-unverified-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let calls = Arc::new(AtomicUsize::new(0));
    let started = Arc::new(Notify::new());
    let session = Arc::new(Mutex::new(None));
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            calls: calls.clone(),
            started: started.clone(),
            session: session.clone(),
            repeated: false,
            block_first: false,
            verified: false,
            registered: None,
        }),
        clock.clone(),
    ));
    let task = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), input())
                .await
        })
    };
    started.notified().await;
    for _ in 0..10000 {
        if clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(clock.pending_waiters() > 0);
    clock.advance(Duration::from_secs(5));
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .unwrap()
            .unwrap()
            .err()
            .unwrap()
            .code,
        "EXECUTION_FAILED"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let id = SessionId::new(session.lock().unwrap().clone().unwrap()).unwrap();
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    let loaded = reopened
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(
        loaded.snapshot.executions.last().unwrap().failure_kind,
        None
    );
    assert!(
        reopened
            .immediate_transaction(|tx| noko_store_sqlite::attempt_proof::require_settled(
                tx, &id, "owner"
            ))
            .is_err()
    );
    assert!(
        noko_store_sqlite::attempt_proof::claim(
            &reopened,
            &loaded.snapshot,
            "owner",
            "trusted",
            loaded.admission.as_ref(),
            "replacement"
        )
        .is_err()
    );
    drop(reopened);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn override_drives_real_watchdog_and_persists_owner_bound_evidence() {
    let root = std::env::temp_dir().join(format!("noko-overrides-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let calls = Arc::new(AtomicUsize::new(0));
    let started = Arc::new(Notify::new());
    let session = Arc::new(Mutex::new(None));
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            calls: calls.clone(),
            started: started.clone(),
            session: session.clone(),
            repeated: false,
            block_first: false,
            verified: true,
            registered: None,
        }),
        clock.clone(),
    ));
    let mut invalid = input();
    invalid
        .stall_recovery
        .as_mut()
        .unwrap()
        .stall_threshold_seconds = Some(4);
    assert!(
        provider
            .execute_workflow(&principal("owner"), invalid)
            .await
            .is_err()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let run = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), input())
                .await
        })
    };
    started.notified().await;
    for _ in 0..1000 {
        if clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(
        clock.pending_waiters() > 0,
        "watchdog did not register its timer"
    );
    clock.advance(Duration::from_secs(5));
    let result = tokio::time::timeout(Duration::from_secs(5), run)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(result.err().unwrap().code, "EXECUTION_FAILED");
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let id = SessionId::new(session.lock().unwrap().clone().unwrap()).unwrap();
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert!(
        reopened
            .load_owned_snapshot(&id, "other")
            .unwrap()
            .is_none()
    );
    let (_, snapshot) = reopened.load_owned_snapshot(&id, "owner").unwrap().unwrap();
    assert_eq!(snapshot.executions.len(), 1);
    assert_eq!(
        snapshot.executions[0].failure_kind,
        Some(FailureKind::Stalled)
    );
    let policy = &snapshot.metadata["_nokoRecoveryWitness"]["stallRecovery"];
    assert_eq!(
        policy["input"],
        json!({
            "enabled": true, "checkIntervalSeconds": 5, "stallThresholdSeconds": 5,
            "strategy": "rerun", "maxHandoverRestarts": 0
        })
    );
    assert_eq!(policy["effective"]["work"]["node"], "work");
    assert_eq!(policy["effective"]["work"]["stallThresholdSeconds"], 5);
    assert_eq!(policy["effective"]["work"]["checkIntervalSeconds"], 5);
    assert_eq!(policy["effective"]["work"]["maxHandoverRestarts"], 0);
    drop(reopened);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn repeated_node_step_policies_are_restored_on_owner_resume() {
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-overrides-repeat-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let calls = Arc::new(AtomicUsize::new(0));
    let started = Arc::new(Notify::new());
    let session = Arc::new(Mutex::new(None));
    let mut factory = Factory {
        clock: clock.clone(),
        calls: calls.clone(),
        started: started.clone(),
        session: session.clone(),
        repeated: true,
        block_first: false,
        verified: true,
        registered: None,
    };
    let registered: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(factory.monitored());
    factory.registered = Some(registered.clone());
    let factory = Arc::new(factory);
    let registration =
        DirectDriverRegistration::new("fixture-direct-v1".into(), registered).unwrap();
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock.clone())
            .with_direct_driver(registration)
            .with_execution_locks(registry.clone()),
    );
    let mut request = input();
    request.max_steps = Some(2);
    request
        .stall_recovery
        .as_mut()
        .unwrap()
        .stall_threshold_seconds = None;
    let run = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), request)
                .await
        })
    };
    for _ in 0..10000 {
        if calls.load(Ordering::SeqCst) == 2 && clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    assert!(clock.pending_waiters() > 0);
    clock.advance(Duration::from_secs(10));
    for _ in 0..10000 {
        if clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(!run.is_finished());
    assert!(clock.pending_waiters() > 0);
    clock.advance(Duration::from_secs(5));
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap()
            .err()
            .unwrap()
            .code,
        "EXECUTION_FAILED"
    );
    let id = SessionId::new(session.lock().unwrap().clone().unwrap()).unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    let snapshot = loaded.snapshot;
    assert_eq!(
        snapshot.executions.last().unwrap().failure_kind,
        Some(FailureKind::Stalled)
    );
    let effective = &snapshot.metadata["_nokoRecoveryWitness"]["stallRecovery"]["effective"];
    assert_eq!(effective["first"]["node"], "work");
    assert_eq!(effective["second"]["node"], "work");
    assert_eq!(effective["first"]["stallThresholdSeconds"], 10);
    assert_eq!(effective["second"]["stallThresholdSeconds"], 15);
    let mut suspended = snapshot.clone();
    let resumed_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    suspended.session_id = resumed_id.clone();
    suspended.root_session_id = resumed_id.clone();
    suspended.status = SessionStatus::Suspended;
    suspended.failure_kind = None;
    suspended.current_step_id = Some(StepId::new("second").unwrap());
    // Seed one settled historical route as required by durable recovery.
    suspended.executions.truncate(1);
    let mut running = suspended.clone();
    running.executions[0].status = ExecutionStatus::Running;
    let mut created = running.clone();
    created.status = SessionStatus::Created;
    created.executions.clear();
    created.messages.clear();
    noko_store_sqlite::attempt_proof::create_claimed(
        &store,
        &created,
        "owner",
        "trusted",
        &admission,
        "fixture-initial",
    )
    .unwrap();
    noko_store_sqlite::attempt_proof::release_reserved(
        &store,
        &resumed_id,
        "owner",
        "fixture-initial",
    )
    .unwrap();
    store.save(&running).unwrap();
    store
        .record_execution_route(
            &resumed_id,
            "owner",
            &running.executions[0].execution_id,
            Some("fixture-direct-v1"),
        )
        .unwrap();
    store.save(&suspended).unwrap();
    let mut tampered = suspended.clone();
    let tampered_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    tampered.session_id = tampered_id.clone();
    tampered.root_session_id = tampered_id.clone();
    tampered.metadata["_nokoRecoveryWitness"]["stallRecovery"]["effective"]["second"]["stallThresholdSeconds"] =
        json!(5);
    store
        .create_owned_snapshot_with_admission(&tampered, "owner", "trusted", &admission)
        .unwrap();
    let mut deleted = suspended.clone();
    let deleted_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    deleted.session_id = deleted_id.clone();
    deleted.root_session_id = deleted_id.clone();
    deleted.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("stallRecovery");
    store
        .create_owned_snapshot_with_admission(&deleted, "owner", "trusted", &admission)
        .unwrap();
    let resume = |id: &SessionId| ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        provider
            .resume_session(&principal("other"), resume(&resumed_id))
            .await
            .is_err()
    );
    assert!(
        provider
            .resume_session(&principal("owner"), resume(&tampered_id))
            .await
            .is_err()
    );
    assert!(
        provider
            .resume_session(&principal("owner"), resume(&deleted_id))
            .await
            .is_err()
    );
    assert_eq!(
        store
            .load_owned_snapshot(&deleted_id, "owner")
            .unwrap()
            .unwrap()
            .1,
        deleted
    );
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    assert!(
        store
            .direct_route_history_matches(
                &resumed_id,
                "owner",
                &[suspended.executions[0].execution_id.clone()],
                "fixture-direct-v1"
            )
            .unwrap(),
        "fixture must retain direct route evidence"
    );
    let durable = store
        .load_owned_snapshot_with_admission(&resumed_id, "owner")
        .unwrap()
        .unwrap();
    noko_store_sqlite::attempt_proof::claim(
        &store,
        &durable.snapshot,
        "owner",
        "trusted",
        durable.admission.as_ref(),
        "fixture-check",
    )
    .expect("fixture claim");
    noko_store_sqlite::attempt_proof::release_reserved(
        &store,
        &resumed_id,
        "owner",
        "fixture-check",
    )
    .expect("fixture release");
    let mut task = {
        let provider = provider.clone();
        let request = resume(&resumed_id);
        tokio::spawn(async move { provider.resume_session(&principal("owner"), request).await })
    };
    for _ in 0..10000 {
        if calls.load(Ordering::SeqCst) == 3 && clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    if task.is_finished() {
        let result = (&mut task).await.unwrap();
        panic!(
            "resume ended before dispatch: {}",
            result.err().map_or_else(
                || "unexpected success".into(),
                |error| format!("{}: {}", error.code, error.message)
            )
        );
    }
    assert_eq!(calls.load(Ordering::SeqCst), 3);
    assert!(clock.pending_waiters() > 0);
    clock.advance(Duration::from_secs(15));
    assert!(
        tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert!(
        reopened
            .load_owned_snapshot(&resumed_id, "other")
            .unwrap()
            .is_none()
    );
    let resumed = reopened
        .load_owned_snapshot(&resumed_id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(
        resumed.executions.last().unwrap().failure_kind,
        Some(FailureKind::Stalled)
    );
    assert_eq!(
        resumed.metadata["_nokoRecoveryWitness"],
        snapshot.metadata["_nokoRecoveryWitness"]
    );
    drop(reopened);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn repeated_node_first_step_uses_its_own_watchdog_threshold() {
    let root = std::env::temp_dir().join(format!("noko-overrides-first-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let calls = Arc::new(AtomicUsize::new(0));
    let session = Arc::new(Mutex::new(None));
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            calls: calls.clone(),
            started: Arc::new(Notify::new()),
            session: session.clone(),
            repeated: true,
            block_first: true,
            verified: true,
            registered: None,
        }),
        clock.clone(),
    ));
    let mut request = input();
    request.max_steps = Some(2);
    request
        .stall_recovery
        .as_mut()
        .unwrap()
        .stall_threshold_seconds = None;
    let run = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), request)
                .await
        })
    };
    for _ in 0..10000 {
        if calls.load(Ordering::SeqCst) == 1 && clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(clock.pending_waiters() > 0);
    clock.advance(Duration::from_secs(5));
    for _ in 0..10000 {
        if clock.pending_waiters() > 0 {
            break;
        }
        tokio::task::yield_now().await;
    }
    assert!(clock.pending_waiters() > 0);
    assert!(!run.is_finished());
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    clock.advance(Duration::from_secs(5));
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), run)
            .await
            .unwrap()
            .unwrap()
            .err()
            .unwrap()
            .code,
        "EXECUTION_FAILED"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let id = SessionId::new(session.lock().unwrap().clone().unwrap()).unwrap();
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    let snapshot = reopened
        .load_owned_snapshot(&id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(snapshot.executions.len(), 1);
    assert_eq!(snapshot.executions[0].step_id.as_str(), "first");
    assert_eq!(
        snapshot.executions[0].failure_kind,
        Some(FailureKind::Stalled)
    );
    assert_eq!(
        snapshot.metadata["_nokoRecoveryWitness"]["stallRecovery"]["effective"]["first"]["stallThresholdSeconds"],
        10
    );
    assert_eq!(
        snapshot.metadata["_nokoRecoveryWitness"]["stallRecovery"]["effective"]["second"]["stallThresholdSeconds"],
        15
    );
    drop(reopened);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

// Records the exact trusted snapshot seen at each post-preflight factory boundary.
struct PayloadFactory {
    inner: Factory,
    seen: Arc<Mutex<Vec<NodePayloads>>>,
}
impl ExecutionFactory for PayloadFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.inner.resolve("trusted", instance)?;
        trusted.payloads = NodePayloads::from([(
            NodeId::new("work").unwrap(),
            if name == "invalid" {
                json!({"nodeType":"agent", "timeoutMs":0})
            } else {
                json!({"nodeType":"agent", "model":"fixture-model", "sandbox":{"backend":"container", "container":{"runtime":"default"}}})
            },
        )]);
        Ok(trusted)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.seen.lock().unwrap().push(payloads.clone());
        self.inner.driver(workflow, payloads)
    }
    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        self.seen.lock().unwrap().push(payloads.clone());
        Err(ExecutionRejection {
            code: "FIXTURE_STOP".into(),
            message: "fixture stops before execution".into(),
        })
    }
}

#[tokio::test]
async fn authenticated_admission_binds_validated_payloads_to_both_factories() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};

    let root = std::env::temp_dir().join(format!("noko-payload-binding-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(FakeClock::new(SystemClock.now()));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let factory = PayloadFactory {
        inner: Factory {
            clock: clock.clone(),
            calls: Arc::new(AtomicUsize::new(0)),
            started: Arc::new(Notify::new()),
            session: Arc::new(Mutex::new(None)),
            repeated: false,
            block_first: false,
            verified: true,
            registered: None,
        },
        seen: seen.clone(),
    };
    let provider = Arc::new(SqliteExecutionProvider::new(
        store,
        Arc::new(factory),
        clock,
    ));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let mutation = |name: &str| {
        format!(
            "mutation {{ executeWorkflow(input: {{workflowName: \"{name}\", stallRecovery: {{enabled: true, checkIntervalSeconds: 5, stallThresholdSeconds: 5}}}}) {{ status }} }}"
        )
    };
    let unauthenticated = schema.execute(Request::new(mutation("trusted"))).await;
    assert!(!unauthenticated.errors.is_empty());
    assert!(seen.lock().unwrap().is_empty());
    let invalid = schema
        .execute(Request::new(mutation("invalid")).data(principal("owner")))
        .await;
    assert!(
        invalid
            .errors
            .iter()
            .any(|e| e.message.contains("Workflow failed validation")),
        "{:?}",
        invalid.errors
    );
    assert!(seen.lock().unwrap().is_empty());
    let valid = schema
        .execute(Request::new(mutation("trusted")).data(principal("owner")))
        .await;
    assert!(
        valid
            .errors
            .iter()
            .any(|e| e.message.contains("fixture stops")),
        "{:?}",
        valid.errors
    );
    let expected = NodePayloads::from([(
        NodeId::new("work").unwrap(),
        json!({"nodeType":"agent", "model":"fixture-model", "sandbox":{"backend":"container", "container":{"runtime":"default"}}}),
    )]);
    assert_eq!(*seen.lock().unwrap(), vec![expected.clone(), expected]);
    drop(schema);
    std::fs::remove_dir_all(root).unwrap();
}
