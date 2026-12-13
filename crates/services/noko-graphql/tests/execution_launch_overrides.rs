#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecuteWorkflowOptionsInput, ExecutionFactory, ExecutionPrincipal,
        ExecutionProvider, ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow,
    },
};
use noko_runner::{
    dispatch::{
        BackendEventReceipt, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredDriver, MonitoredOutput},
        execution::StagedStepOutput,
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError,
    SessionId, SessionSnapshot, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
};
use tokio::sync::oneshot;

struct Output(Mutex<Option<oneshot::Sender<String>>>);
impl MonitoredOutput for Output {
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
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if step.step.id.as_str() == "start" {
            if let Some(tx) = self.0.lock().unwrap().take() {
                let _ = tx.send(snapshot.session_id.as_str().into());
            }
            Ok(Some(StepId::new("wait").unwrap()))
        } else {
            Ok(None)
        }
    }
}
struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!()
    }
}
struct Factory {
    clock: Arc<dyn Clock>,
    output: Arc<Output>,
    authored: Option<Value>,
    seen: Arc<Mutex<Option<NodePayloads>>>,
    instance_drift: Arc<std::sync::atomic::AtomicU8>,
}
impl ExecutionFactory for Factory {
    fn resolve_with_instance_digest(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<(TrustedWorkflow, Option<String>), ExecutionRejection> {
        let workflow = self.resolve(name, instance)?;
        let digest = instance.map(|_| {
            if self
                .instance_drift
                .load(std::sync::atomic::Ordering::SeqCst)
                == 1
            {
                "b".repeat(64)
            } else {
                "a".repeat(64)
            }
        });
        Ok((workflow, digest))
    }
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name != "trusted" || instance.is_some_and(|name| name != "instance") {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        Ok(TrustedWorkflow { name: "trusted".into(), definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"projection"}], "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}]})).unwrap()).unwrap(), payloads: self.authored.clone().map(|p| NodePayloads::from([(NodeId::new("start").unwrap(), p)])).unwrap_or_default(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: if instance.is_some() && self.instance_drift.load(std::sync::atomic::Ordering::SeqCst) == 2 { 42 } else { 0 } })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        *self.seen.lock().unwrap() = Some(payloads.clone());
        let output: Arc<dyn MonitoredOutput> = self.output.clone();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([
                (NodeId::new("start").unwrap(), DispatchNode::Projection),
                (NodeId::new("wait").unwrap(), DispatchNode::Projection),
            ]),
            monitored: Arc::new(MonitoredDriver {
                nodes: BTreeMap::new(),
                clock: self.clock.clone(),
                receipt: Arc::new(Receipt),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: output.clone(),
            }),
            output,
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
fn principal(id: &str) -> Principal {
    ExecutionPrincipal::for_test(id, Scope::Operate, true)
}

struct Fixture {
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    provider: SqliteExecutionProvider,
    seen: Arc<Mutex<Option<NodePayloads>>>,
    instance_drift: Arc<std::sync::atomic::AtomicU8>,
}
impl Fixture {
    fn new() -> Self {
        Self::with_payload(None)
    }
    fn with_payload(authored: Option<Value>) -> Self {
        use noko_retention::exec_lock::SessionExecutionLockRegistry;
        let root =
            std::env::temp_dir().join(format!("noko-launch-options-{}", uuid::Uuid::new_v4()));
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
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let seen = Arc::new(Mutex::new(None));
        let instance_drift = Arc::new(std::sync::atomic::AtomicU8::new(0));
        let factory = Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(None))),
            authored,
            seen: seen.clone(),
            instance_drift: instance_drift.clone(),
        });
        let provider = SqliteExecutionProvider::new(store.clone(), factory, clock)
            .with_execution_locks(registry)
            .with_local_routes();
        Self {
            root,
            store,
            provider,
            seen,
            instance_drift,
        }
    }
    async fn launch(
        &self,
        input: ExecuteWorkflowInput,
        options: ExecuteWorkflowOptionsInput,
    ) -> SessionId {
        let result = self
            .provider
            .execute_workflow_with_options(&principal("owner"), input, options)
            .await
            .unwrap();
        SessionId::new(result.session_id).unwrap()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
        workflow_name: "trusted".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: Some(2),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    }
}

#[tokio::test]
async fn launch_without_overrides_keeps_legacy_admission() {
    let fixture = Fixture::new();
    let id = fixture
        .launch(input(), ExecuteWorkflowOptionsInput::default())
        .await;
    let loaded = fixture
        .store
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    assert!(admission.get("launchOverrides").is_none());
    assert!(admission.get("launchOverridesSha256").is_none());
    assert!(
        loaded
            .snapshot
            .metadata
            .get("_nokoLaunchOverridesVersion")
            .is_none()
    );
    assert!(
        loaded.snapshot.metadata["_nokoRecoveryWitness"]
            .get("launchOverrides")
            .is_none()
    );
}

#[tokio::test]
async fn launch_overrides_persist_in_admission_and_witness() {
    let fixture = Fixture::new();
    let mut request = input();
    request.max_concurrency = Some(1);
    let id = fixture
        .launch(request, ExecuteWorkflowOptionsInput::default())
        .await;
    let loaded = fixture
        .store
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    assert_eq!(admission["launchOverrides"]["version"], 1);
    assert_eq!(admission["launchOverrides"]["maxConcurrency"], 1);
    assert!(
        admission["launchOverridesSha256"]
            .as_str()
            .is_some_and(|s| s.len() == 64)
    );
    assert_eq!(loaded.snapshot.metadata["_nokoLaunchOverridesVersion"], 1);
    assert_eq!(
        loaded.snapshot.metadata["_nokoRecoveryWitness"]["launchOverrides"],
        admission["launchOverrides"]
    );
}

#[tokio::test]
async fn entry_step_launch_starts_at_step() {
    use noko_session::SessionStore;
    let fixture = Fixture::new();
    let id = fixture
        .launch(
            input(),
            ExecuteWorkflowOptionsInput {
                entry_step: Some("wait".into()),
            },
        )
        .await;
    let claimed = fixture.store.load(&id).unwrap();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let unclaimed_provider = SqliteExecutionProvider::new(
        fixture.store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(None))),
            authored: None,
            seen: Arc::new(Mutex::new(None)),
            instance_drift: Arc::new(std::sync::atomic::AtomicU8::new(0)),
        }),
        clock,
    )
    .with_local_routes();
    let result = unclaimed_provider
        .execute_workflow_with_options(
            &principal("owner"),
            input(),
            ExecuteWorkflowOptionsInput {
                entry_step: Some("wait".into()),
            },
        )
        .await
        .unwrap();
    let unclaimed_id = SessionId::new(result.session_id).unwrap();
    let unclaimed = fixture.store.load(&unclaimed_id).unwrap();
    for snapshot in [&claimed, &unclaimed] {
        assert_eq!(snapshot.executions.len(), 1);
        assert_eq!(snapshot.executions[0].step_id.as_str(), "wait");
        assert_eq!(snapshot.metadata["_nokoEntryStep"], "wait");
    }
    let connection = schema::open(&fixture.root).unwrap();
    let claimed_protocol = |id: &SessionId| -> bool {
        connection
            .connection()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
                params![id.as_str()],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            )
            .unwrap()
    };
    assert!(claimed_protocol(&id));
    assert!(!claimed_protocol(&unclaimed_id));
}

// Fanout cap wrappers are covered by max_concurrency_caps_fanout_wave in
// native_dispatch unit tests. An unclaimed launch cannot pin a wave: the
// runner requires a durable claim before planning any fanout publication.

#[tokio::test]
async fn node_patch_rejects_unknown_node_frozen_model_and_sandbox_widening() {
    let fixture = Fixture::new();
    let mut request = input();
    request.node_patch = Some(
        noko_graphql::registry::WorkflowJsonObject::new(json!({"unknown":{"model":"other"}}))
            .unwrap(),
    );
    let error = fixture
        .provider
        .execute_workflow_with_options(
            &principal("owner"),
            request,
            ExecuteWorkflowOptionsInput::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "INVALID_EXECUTION");
    let fixture = Fixture::with_payload(Some(
        json!({"nodeType":"projection", "model":"original", "modelFreeze":true}),
    ));
    let mut request = input();
    request.node_patch = Some(
        noko_graphql::registry::WorkflowJsonObject::new(json!({"start":{"model":"other"}}))
            .unwrap(),
    );
    let error = fixture
        .provider
        .execute_workflow_with_options(
            &principal("owner"),
            request,
            ExecuteWorkflowOptionsInput::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "INVALID_EXECUTION");
    let fixture = Fixture::with_payload(Some(json!({"nodeType":"projection"})));
    let mut request = input();
    request.node_patch = Some(
        noko_graphql::registry::WorkflowJsonObject::new(
            json!({"start":{"agentSandbox":"danger-full-access"}}),
        )
        .unwrap(),
    );
    let error = fixture
        .provider
        .execute_workflow_with_options(
            &principal("owner"),
            request,
            ExecuteWorkflowOptionsInput::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "INVALID_EXECUTION");
}

#[tokio::test]
async fn rerun_max_steps_rewrites_destination_admission_only() {
    use noko_graphql::execution::{RerunSessionInput, RerunSessionOptionsInput};
    let fixture = Fixture::new();
    let source = fixture
        .launch(input(), ExecuteWorkflowOptionsInput::default())
        .await;
    let bytes = || -> Vec<u8> {
        schema::open(&fixture.root)
            .unwrap()
            .connection()
            .query_row(
                "SELECT admission_json FROM workflow_execution_admissions WHERE session_id=?1",
                params![source.as_str()],
                |row| row.get(0),
            )
            .unwrap()
    };
    let before = bytes();
    let result = fixture
        .provider
        .rerun_session_with_options(
            &principal("owner"),
            RerunSessionInput {
                workflow_id: "fixture".into(),
                session_id: source.to_string(),
                step_id: "wait".into(),
                manager_session_id: None,
            },
            RerunSessionOptionsInput {
                preserve_history: None,
                max_steps: Some(7),
            },
        )
        .await
        .unwrap();
    assert_eq!(bytes(), before);
    let destination = SessionId::new(result.session_id.unwrap()).unwrap();
    let loaded = fixture
        .store
        .load_owned_snapshot_with_admission(&destination, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.admission.unwrap()["maxSteps"], 7);
    assert_eq!(
        loaded.snapshot.metadata["_nokoRecoveryWitness"]["maxSteps"],
        7
    );
}

#[tokio::test]
async fn rerun_inherits_launch_overrides() {
    use noko_graphql::execution::{RerunSessionInput, RerunSessionOptionsInput};
    let fixture = Fixture::new();
    let mut request = input();
    request.max_concurrency = Some(1);
    let source = fixture
        .launch(request, ExecuteWorkflowOptionsInput::default())
        .await;
    let original = fixture
        .store
        .load_owned_snapshot_with_admission(&source, "owner")
        .unwrap()
        .unwrap()
        .admission
        .unwrap();
    let result = fixture
        .provider
        .rerun_session_with_options(
            &principal("owner"),
            RerunSessionInput {
                workflow_id: "fixture".into(),
                session_id: source.to_string(),
                step_id: "wait".into(),
                manager_session_id: None,
            },
            RerunSessionOptionsInput::default(),
        )
        .await
        .unwrap();
    let destination = SessionId::new(result.session_id.unwrap()).unwrap();
    let loaded = fixture
        .store
        .load_owned_snapshot_with_admission(&destination, "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    assert_eq!(admission["launchOverrides"], original["launchOverrides"]);
    assert_eq!(
        admission["launchOverridesSha256"],
        original["launchOverridesSha256"]
    );
    assert_eq!(
        loaded.snapshot.metadata["_nokoRecoveryWitness"]["launchOverrides"],
        admission["launchOverrides"]
    );
}

async fn interrupted_fixture() -> (Fixture, SessionId) {
    interrupted_fixture_with_instance(false).await
}

async fn interrupted_fixture_with_instance(instance: bool) -> (Fixture, SessionId) {
    use noko_session::{SessionStatus, SessionStore};
    let fixture = Fixture::with_payload(Some(json!({"model":"original"})));
    let mut request = input();
    if instance {
        request.instance_identity = Some("instance".into());
    }
    request.node_patch = Some(
        noko_graphql::registry::WorkflowJsonObject::new(json!({"start":{"model":"patched"}}))
            .unwrap(),
    );
    request.max_concurrency = Some(1);
    let source = fixture
        .launch(
            request,
            ExecuteWorkflowOptionsInput {
                entry_step: Some("start".into()),
            },
        )
        .await;
    let loaded = fixture
        .store
        .load_owned_snapshot_with_admission(&source, "owner")
        .unwrap()
        .unwrap();
    let id = source;
    let mut snapshot = loaded.snapshot;
    snapshot.status = SessionStatus::Running;
    snapshot.current_step_id = Some(StepId::new("wait").unwrap());
    snapshot.executions.truncate(1);
    snapshot.messages.clear();
    fixture.store.save(&snapshot).unwrap();
    *fixture.seen.lock().unwrap() = None;
    (fixture, id)
}

#[tokio::test]
async fn instance_recovery_resumes_unchanged_and_rejects_missing_or_drifted_binding() {
    use noko_graphql::execution::ResumeSessionInput;
    for case in [
        "unchanged",
        "missing",
        "digest",
        "instance_digest_drift",
        "instance_loop_drift",
    ] {
        let (fixture, id) = interrupted_fixture_with_instance(true).await;
        if case == "instance_digest_drift" || case == "instance_loop_drift" {
            fixture.instance_drift.store(
                if case == "instance_digest_drift" {
                    1
                } else {
                    2
                },
                std::sync::atomic::Ordering::SeqCst,
            );
        } else if case == "missing" || case == "digest" {
            let mut admission = fixture
                .store
                .load_owned_snapshot_with_admission(&id, "owner")
                .unwrap()
                .unwrap()
                .admission
                .unwrap();
            if case == "missing" {
                admission["instanceBinding"]
                    .as_object_mut()
                    .unwrap()
                    .remove("instanceDigest");
            } else {
                admission["instanceBinding"]["sha256"] = json!("wrong");
            }
            let bytes = serde_json::to_vec(&admission).unwrap();
            fixture.store.transaction(|tx| { tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=?1 WHERE session_id=?2", params![&bytes, id.as_str()]).unwrap(); Ok(()) }).unwrap();
        }
        let before = fixture
            .store
            .load_owned_snapshot_with_admission(&id, "owner")
            .unwrap()
            .unwrap()
            .snapshot;
        let result = fixture
            .provider
            .resume_session(
                &principal("owner"),
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: id.to_string(),
                    manager_session_id: None,
                },
            )
            .await;
        if case == "unchanged" {
            assert_eq!(result.unwrap().status.as_deref(), Some("completed"));
        } else {
            assert_eq!(
                result.err().expect("tampered binding was accepted").code,
                "SESSION_CONTROL_UNAVAILABLE",
                "{case}"
            );
            assert!(fixture.seen.lock().unwrap().is_none());
            let after = fixture
                .store
                .load_owned_snapshot_with_admission(&id, "owner")
                .unwrap()
                .unwrap()
                .snapshot;
            assert_eq!(before, after, "{case}");
        }
    }
}

#[tokio::test]
async fn recovery_reapplies_launch_overrides() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_session::SessionStore;
    let (fixture, id) = interrupted_fixture().await;
    let result = fixture
        .provider
        .resume_session(
            &principal("owner"),
            ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.to_string(),
                manager_session_id: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(result.status.as_deref(), Some("completed"));
    let seen = fixture.seen.lock().unwrap();
    assert_eq!(
        seen.as_ref().unwrap()[&NodeId::new("start").unwrap()]["model"],
        "patched"
    );
    let snapshot = fixture.store.load(&id).unwrap();
    assert_eq!(snapshot.metadata["_nokoEntryStep"], "start");
    assert_eq!(
        snapshot.metadata["_nokoRecoveryWitness"]["launchOverrides"]["maxConcurrency"],
        1
    );
}

#[tokio::test]
async fn recovery_rejects_tampered_launch_overrides() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_session::SessionStore;
    for tamper in ["sha", "admission", "witness", "marker", "guard"] {
        let (fixture, id) = interrupted_fixture().await;
        if matches!(tamper, "sha" | "admission") {
            let mut admission = fixture
                .store
                .load_owned_snapshot_with_admission(&id, "owner")
                .unwrap()
                .unwrap()
                .admission
                .unwrap();
            if tamper == "sha" {
                admission["launchOverridesSha256"] = json!("wrong");
            } else {
                admission["launchOverrides"]["maxConcurrency"] = json!(2);
            }
            let bytes = serde_json::to_vec(&admission).unwrap();
            fixture.store.transaction(|tx| { tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=?1 WHERE session_id=?2", params![&bytes, id.as_str()]).unwrap(); Ok(()) }).unwrap();
        } else {
            let mut snapshot = fixture.store.load(&id).unwrap();
            if tamper == "witness" {
                snapshot.metadata["_nokoRecoveryWitness"]["launchOverrides"]["maxConcurrency"] =
                    json!(2);
            } else if tamper == "guard" {
                snapshot.metadata["_nokoDisableDefaultLoopGuard"] = json!(true);
            } else {
                snapshot
                    .metadata
                    .as_object_mut()
                    .unwrap()
                    .remove("_nokoLaunchOverridesVersion");
            }
            fixture.store.save(&snapshot).unwrap();
        }
        let result = fixture
            .provider
            .resume_session(
                &principal("owner"),
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: id.to_string(),
                    manager_session_id: None,
                },
            )
            .await;
        assert!(result.is_err(), "tamper {tamper} was accepted");
        assert!(fixture.seen.lock().unwrap().is_none());
    }
}

#[tokio::test]
async fn recovery_rejects_a_tampered_default_loop_guard_flag() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_session::{SessionStatus, SessionStore};
    const GUARD: &str = "_nokoDisableDefaultLoopGuard";
    // (launched with the guard disabled, tampered value)
    for (disabled, tampered) in [
        (false, Some(json!(true))),
        (true, None),
        (true, Some(json!(false))),
    ] {
        let fixture = Fixture::new();
        let mut request = input();
        if disabled {
            // A disabled guard takes the ceiling budget, not a caller's.
            request.max_steps = None;
            request.disable_default_loop_guard = Some(true);
        }
        let id = fixture
            .launch(request, ExecuteWorkflowOptionsInput::default())
            .await;
        let mut snapshot = fixture.store.load(&id).unwrap();
        assert_eq!(snapshot.metadata.get(GUARD).is_some(), disabled);
        snapshot.status = SessionStatus::Running;
        snapshot.current_step_id = Some(StepId::new("wait").unwrap());
        snapshot.executions.truncate(1);
        snapshot.messages.clear();
        let metadata = snapshot.metadata.as_object_mut().unwrap();
        match tampered.clone() {
            Some(value) => metadata.insert(GUARD.into(), value),
            None => metadata.remove(GUARD),
        };
        fixture.store.save(&snapshot).unwrap();
        *fixture.seen.lock().unwrap() = None;
        let result = fixture
            .provider
            .resume_session(
                &principal("owner"),
                ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: id.to_string(),
                    manager_session_id: None,
                },
            )
            .await;
        assert!(result.is_err(), "{disabled} {tampered:?} was accepted");
        assert!(fixture.seen.lock().unwrap().is_none());
    }
}

#[tokio::test]
async fn rerun_preserve_history_imports_verified_prefix() {
    use noko_graphql::execution::{RerunSessionInput, RerunSessionOptionsInput};
    use noko_session::SessionStore;
    let fixture = Fixture::new();
    let source = fixture
        .launch(input(), ExecuteWorkflowOptionsInput::default())
        .await;
    let mut source_snapshot = fixture.store.load(&source).unwrap();
    source_snapshot.status = noko_session::SessionStatus::Failed;
    let failed = source_snapshot.executions.last_mut().unwrap();
    failed.status = noko_session::ExecutionStatus::Failed;
    failed.accepted_output = None;
    failed.output_digest = None;
    fixture.store.save(&source_snapshot).unwrap();
    let result = fixture
        .provider
        .rerun_session_with_options(
            &principal("owner"),
            RerunSessionInput {
                workflow_id: "fixture".into(),
                session_id: source.to_string(),
                step_id: "wait".into(),
                manager_session_id: None,
            },
            RerunSessionOptionsInput {
                preserve_history: Some(true),
                max_steps: None,
            },
        )
        .await
        .unwrap();
    let destination = fixture
        .store
        .load(&SessionId::new(result.session_id.unwrap()).unwrap())
        .unwrap();
    assert_eq!(destination.parent_session_id.as_ref(), Some(&source));
    assert_eq!(destination.root_session_id, source_snapshot.root_session_id);
    assert_eq!(
        destination.executions[0].step_id,
        source_snapshot.executions[0].step_id
    );
    assert_eq!(
        destination.executions[0].accepted_output,
        source_snapshot.executions[0].accepted_output
    );
    assert_eq!(destination.executions[1].step_id.as_str(), "wait");
}

#[tokio::test]
async fn node_patch_applies_to_dispatched_payload() {
    let fixture = Fixture::with_payload(Some(json!({"model":"original"})));
    let mut request = input();
    request.node_patch = Some(
        noko_graphql::registry::WorkflowJsonObject::new(json!({"start":{"model":"patched"}}))
            .unwrap(),
    );
    fixture
        .launch(request, ExecuteWorkflowOptionsInput::default())
        .await;
    assert_eq!(
        fixture.seen.lock().unwrap().as_ref().unwrap()[&NodeId::new("start").unwrap()]["model"],
        "patched"
    );
}

#[tokio::test]
async fn disabled_loop_guard_persists_ceiling_budget() {
    let fixture = Fixture::new();
    let mut request = input();
    request.max_steps = None;
    request.disable_default_loop_guard = Some(true);
    let id = fixture
        .launch(request, ExecuteWorkflowOptionsInput::default())
        .await;
    let snapshot = fixture
        .store
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap()
        .snapshot;
    assert_eq!(
        snapshot.metadata["_nokoRecoveryWitness"]["maxSteps"],
        1_000_000
    );
}

struct LoopOutput;
impl MonitoredOutput for LoopOutput {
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
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(if step.step.id.as_str() == "again" {
            Some(
                StepId::new(if snapshot.executions.len() >= 8 {
                    "end"
                } else {
                    "again"
                })
                .unwrap(),
            )
        } else {
            None
        })
    }
}
struct LoopFactory(Arc<dyn Clock>);
impl ExecutionFactory for LoopFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        Ok(TrustedWorkflow {
            name: "trusted".into(), definition: WorkflowDefinition::materialize(serde_json::from_value(json!({
                "id":"loop-fixture", "nodes":[{"id":"again","kind":"projection"},{"id":"end","kind":"projection"}],
                "transitions":[{"fromStepId":"again","target":{"kind":"local","toStepId":"again"}},{"fromStepId":"again","target":{"kind":"local","toStepId":"end"}}]
            })).unwrap()).unwrap(), payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = Arc::new(LoopOutput);
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: ["again", "end"]
                .into_iter()
                .map(|id| (NodeId::new(id).unwrap(), DispatchNode::Projection))
                .collect(),
            monitored: Arc::new(MonitoredDriver {
                nodes: BTreeMap::new(),
                clock: self.0.clone(),
                receipt: Arc::new(Receipt),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: output.clone(),
            }),
            output,
            clock: self.0.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
#[tokio::test]
async fn disable_default_loop_guard_uses_ceiling_budget() {
    use noko_session::SessionStore;
    let fixture = Fixture::new();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = SqliteExecutionProvider::new(
        fixture.store.clone(),
        Arc::new(LoopFactory(clock.clone())),
        clock,
    );
    let mut request = input();
    request.max_steps = None;
    request.disable_default_loop_guard = Some(true);
    let result = provider
        .execute_workflow(&principal("owner"), request)
        .await
        .unwrap();
    let snapshot = fixture
        .store
        .load(&SessionId::new(result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.status, noko_session::SessionStatus::Completed);
    assert!(snapshot.executions.len() > 2);
    assert_eq!(
        snapshot.metadata["_nokoRecoveryWitness"]["maxSteps"],
        1_000_000
    );
}
