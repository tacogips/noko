use super::*;
use noko_runner::runner::execution::{StepExecutionDriver, StepFailure};
use noko_session::ExecutionId;
use noko_sqlitex::turso::params;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Direct;
impl StepExecutionDriver for Direct {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "start").then(|| StepId::new("next").unwrap()))
    }
}
struct GatedDirect {
    block: std::sync::atomic::AtomicBool,
    started: tokio::sync::Notify,
    calls: std::sync::atomic::AtomicUsize,
}
impl StepExecutionDriver for GatedDirect {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if self.block.load(std::sync::atomic::Ordering::SeqCst) {
                self.started.notify_one();
                cancel.cancelled().await;
                return Err(StepFailure::from("cancelled".to_owned()));
            }
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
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
struct RouteOutput(bool);
impl MonitoredOutput for RouteOutput {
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
        Ok((self.0 && step.step.id.as_str() == "start").then(|| StepId::new("next").unwrap()))
    }
}
struct RouteFactory {
    driver: Arc<dyn StepExecutionDriver>,
    clock: Arc<dyn Clock>,
    mixed: bool,
}

impl ExecutionFactory for RouteFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        let nodes = if self.mixed {
            json!([{"id":"start","kind":"agent"},{"id":"next","kind":"projection"}])
        } else {
            json!([{"id":"start","kind":"agent"}])
        };
        let transitions = if self.mixed {
            json!([{"fromStepId":"start","target":{"kind":"local","toStepId":"next"}}])
        } else {
            json!([])
        };
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(
                    json!({"id":"fixture","nodes":nodes,"transitions":transitions}),
                )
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
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = Arc::new(RouteOutput(self.mixed));
        let mut nodes = BTreeMap::from([(NodeId::new("start").unwrap(), DispatchNode::Monitored)]);
        if self.mixed {
            nodes.insert(NodeId::new("next").unwrap(), DispatchNode::Projection);
        }
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes,
            monitored: self.driver.clone(),
            output,
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}

fn attachment_digest(path: &std::path::Path) -> String {
    ring::digest::digest(&ring::digest::SHA256, &std::fs::read(path).unwrap())
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}
struct AttachmentProjection;
impl noko_session::AttachmentProjector for AttachmentProjection {
    fn project(
        &self,
        attachment: &noko_session::Attachment,
    ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
        Ok(noko_session::ProjectedAttachment {
            value: attachment.value.clone(),
        })
    }
}
struct AttachmentPlugin {
    calls: Arc<std::sync::atomic::AtomicUsize>,
}
impl noko_session::PluginExecutor for AttachmentPlugin {
    fn execute<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        request: &'a noko_session::PluginExecutionRequest,
    ) -> AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async move {
            assert_eq!(request.attachments.len(), 1);
            self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(noko_session::NodeOutcome { output: json!({}) })
        })
    }
}
struct ArtifactRouteFactory {
    base: RouteFactory,
    path: std::path::PathBuf,
    plugin: Arc<dyn noko_session::PluginExecutor>,
}
impl ExecutionFactory for ArtifactRouteFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture","nodes":[{"id":"start","kind":"plugin","pluginId":"noko/audio-segments"}]})).unwrap()).unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog { allowed: [noko_workflow::model::PluginId::new("noko/audio-segments").unwrap()].into() },
            actions: vec![], max_loop_iterations: 0,
        })
    }
    fn artifact_binding(&self, _: &TrustedWorkflow) -> Result<Option<Value>, ExecutionRejection> {
        Ok(Some(
            json!({"start": [{"sha256": attachment_digest(&self.path)}]}),
        ))
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut dispatch = self.base.driver(workflow, payloads)?;
        dispatch.nodes.insert(
            NodeId::new("start").unwrap(),
            DispatchNode::Plugin {
                input: json!({}),
                attachments: vec![noko_session::Attachment {
                    value: json!({"sha256": attachment_digest(&self.path)}),
                }],
            },
        );
        dispatch.plugin_executor = Some(self.plugin.clone());
        dispatch.projector = Arc::new(AttachmentProjection);
        Ok(dispatch)
    }
    fn selects_registered_driver(
        &self,
        dispatch: &DispatchDriver,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        driver: &Arc<dyn StepExecutionDriver>,
    ) -> bool {
        Arc::ptr_eq(driver, &self.base.driver)
            && dispatch
                .plugin_executor
                .as_ref()
                .is_some_and(|plugin| Arc::ptr_eq(plugin, &self.plugin))
            && matches!(
                dispatch.nodes.get(&step.step.node_id),
                Some(DispatchNode::Plugin { .. })
            )
    }
}

#[tokio::test]
async fn dispatched_route_history_survives_reopen_and_requires_complete_identity_match() {
    for (registered, same_driver, mixed, expected) in [
        (true, true, false, true),
        (false, true, false, false),
        (true, false, false, false),
        (true, true, true, false),
    ] {
        let root =
            std::env::temp_dir().join(format!("noko-route-history-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.canonicalize().unwrap();
        let store = Arc::new(SqliteStore::from_database(schema::open(&path).unwrap()));
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let driver: Arc<dyn StepExecutionDriver> = Arc::new(Direct);
        let factory = Arc::new(RouteFactory {
            driver: driver.clone(),
            clock: clock.clone(),
            mixed,
        });
        let mut provider = SqliteExecutionProvider::new(store.clone(), factory, clock);
        if registered {
            let registered_driver = if same_driver {
                driver
            } else {
                Arc::new(Direct)
            };
            provider = provider.with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "driver-v1".into(),
                    registered_driver,
                )
                .unwrap(),
            );
        }
        let result = provider
            .execute_workflow(&principal("owner"), input())
            .await
            .unwrap();
        let session = SessionId::new(&result.session_id).unwrap();
        let snapshot = store.load(&session).unwrap();
        let executions: Vec<_> = snapshot
            .executions
            .iter()
            .map(|e| e.execution_id.clone())
            .collect();
        assert_eq!(executions.len(), if mixed { 2 } else { 1 });
        drop(provider);
        drop(store);
        let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
        assert_eq!(
            reopened
                .direct_route_history_matches(&session, "owner", &executions, "driver-v1")
                .unwrap(),
            expected
        );
        assert!(
            !reopened
                .direct_route_history_matches(&session, "owner", &executions, "other-driver")
                .unwrap()
        );
        assert!(
            !reopened
                .direct_route_history_matches(&session, "other", &executions, "driver-v1")
                .unwrap()
        );
        assert!(
            !reopened
                .direct_route_history_matches(&session, "owner", &[], "driver-v1")
                .unwrap()
        );
        drop(reopened);
        std::fs::remove_dir_all(root).unwrap();
    }
}

async fn graphql_claimed_resume(abort_waiter: bool, tamper_route: bool, artifact: Option<bool>) {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    use noko_session::ExecutionStatus;
    use noko_store_sqlite::attempt_proof;
    let root_guard = tempfile::Builder::new()
        .prefix("nk-p11-resume-")
        .tempdir()
        .unwrap();
    let root = root_guard.path().to_path_buf();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let gated = Arc::new(GatedDirect {
        block: std::sync::atomic::AtomicBool::new(false),
        started: tokio::sync::Notify::new(),
        calls: std::sync::atomic::AtomicUsize::new(0),
    });
    let driver: Arc<dyn StepExecutionDriver> = gated.clone();
    let base = RouteFactory {
        driver: driver.clone(),
        clock: clock.clone(),
        mixed: false,
    };
    let artifact_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let artifact_path = root.join("attachment");
    let factory: Arc<dyn ExecutionFactory> = if artifact.is_some() {
        std::fs::write(&artifact_path, b"original attachment").unwrap();
        Arc::new(ArtifactRouteFactory {
            base,
            path: artifact_path.clone(),
            plugin: Arc::new(AttachmentPlugin {
                calls: artifact_calls.clone(),
            }),
        })
    } else {
        Arc::new(base)
    };
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock)
            .with_execution_locks(locks)
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new("driver-v1".into(), driver)
                    .unwrap(),
            ),
    );
    let completed = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(completed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    let mut base = loaded.snapshot.clone();
    let previous = base.executions[0].clone();
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    base.session_id = id.clone();
    base.root_session_id = id.clone();
    base.status = SessionStatus::Created;
    base.current_step_id = Some(StepId::new("start").unwrap());
    base.executions.clear();
    base.messages.clear();
    attempt_proof::create_claimed(&store, &base, "owner", "trusted", &admission, "initial")
        .unwrap();
    let mut running = base.clone();
    running.status = SessionStatus::Running;
    let mut execution = previous;
    execution.execution_id = ExecutionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    execution.status = ExecutionStatus::Running;
    execution.completed_at = None;
    execution.accepted_output = None;
    execution.metadata = json!({});
    let execution_id = execution.execution_id.clone();
    running.executions.push(execution);
    attempt_proof::transfer(&store, &base, &running, "owner", "initial", &execution_id).unwrap();
    store
        .record_execution_route(&id, "owner", &execution_id, Some("driver-v1"))
        .unwrap();
    let mut settled = running.clone();
    settled.executions[0].status = ExecutionStatus::Completed;
    settled.executions[0].completed_at = Some(settled.executions[0].started_at);
    attempt_proof::settle_claimed(
        &store,
        &running,
        &settled,
        "owner",
        "initial",
        &execution_id,
    )
    .unwrap();
    let mut suspended = settled.clone();
    suspended.status = SessionStatus::Suspended;
    attempt_proof::finish_claimed_attempt(
        &store,
        &settled,
        &suspended,
        "owner",
        "initial",
        &execution_id,
        true,
    )
    .unwrap();
    if artifact == Some(true) {
        std::fs::write(&artifact_path, b"tampered attachment").unwrap();
    }
    if tamper_route {
        store.transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE workflow_execution_routes SET identity = ?1 WHERE session_id = ?2 AND execution_id = ?3",
                    params!["other-driver", id.as_str(), execution_id.as_str()],
                )
                .unwrap();
            Ok(())
        }).unwrap();
    }
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let mutation = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
        id.as_str()
    );
    if tamper_route || artifact == Some(true) {
        let before = gated.calls.load(std::sync::atomic::Ordering::SeqCst);
        let plugin_before = artifact_calls.load(std::sync::atomic::Ordering::SeqCst);
        let response = schema
            .execute(Request::new(mutation).data(principal("owner")))
            .await;
        assert_eq!(response.errors.len(), 1, "{response:?}");
        assert_eq!(
            response.errors[0].extensions.as_ref().unwrap().get("code"),
            Some(&async_graphql::Value::from("SESSION_CONTROL_UNAVAILABLE"))
        );
        assert_eq!(
            gated.calls.load(std::sync::atomic::Ordering::SeqCst),
            before
        );
        assert_eq!(
            artifact_calls.load(std::sync::atomic::Ordering::SeqCst),
            plugin_before
        );
        assert_eq!(store.load(&id).unwrap(), suspended);
        drop(schema);
        drop(provider);
        drop(store);
        return;
    } else if abort_waiter {
        gated.block.store(true, std::sync::atomic::Ordering::SeqCst);
        let waiter = tokio::spawn(async move {
            schema
                .execute(Request::new(mutation).data(principal("owner")))
                .await
        });
        tokio::time::timeout(std::time::Duration::from_secs(5), gated.started.notified())
            .await
            .unwrap();
        waiter.abort();
        assert!(waiter.await.unwrap_err().is_cancelled());
        let stopped = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            provider.stop_session(&principal("owner"), stop(id.as_str(), "fixture")),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    } else {
        let response = schema
            .execute(Request::new(mutation).data(principal("owner")))
            .await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap()["resumeSession"]["status"],
            "completed"
        );
    }
    if artifact.is_some() {
        assert_eq!(artifact_calls.load(std::sync::atomic::Ordering::SeqCst), 2);
    }
    let final_snapshot = store.load(&id).unwrap();
    assert_eq!(
        final_snapshot.status,
        if abort_waiter {
            SessionStatus::Cancelled
        } else {
            SessionStatus::Completed
        }
    );
    assert_eq!(final_snapshot.executions.len(), 2);
    assert!(
        attempt_proof::save_claimed(&store, &suspended, &suspended, "owner", "initial").is_err()
    );
    drop(provider);
    drop(store);
}

#[tokio::test]
async fn graphql_direct_resume_uses_claimed_generation() {
    graphql_claimed_resume(false, false, None).await;
}

#[tokio::test]
async fn graphql_direct_resume_rejects_tampered_route_identity() {
    graphql_claimed_resume(false, true, None).await;
}

#[tokio::test]
async fn graphql_direct_resume_rechecks_attachment_with_attested_route() {
    graphql_claimed_resume(false, false, Some(false)).await;
    graphql_claimed_resume(false, false, Some(true)).await;
    graphql_claimed_resume(false, true, Some(false)).await;
}

#[tokio::test]
async fn legacy_history_without_route_provenance_is_refused_after_reopen() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_retention::exec_lock::SessionExecutionLockRegistry;

    let root = std::env::temp_dir().join(format!("noko-legacy-history-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let driver: Arc<dyn StepExecutionDriver> = Arc::new(Direct);
    let factory = Arc::new(RouteFactory {
        driver: driver.clone(),
        clock: clock.clone(),
        mixed: false,
    });
    let make_provider = |store| {
        SqliteExecutionProvider::new(store, factory.clone(), clock.clone())
            .with_execution_locks(locks.clone())
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "driver-v1".into(),
                    driver.clone(),
                )
                .unwrap(),
            )
    };
    let provider = make_provider(store.clone());
    let result = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(result.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let mut legacy = loaded.snapshot;
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    legacy.session_id = id.clone();
    legacy.root_session_id = id.clone();
    legacy.status = SessionStatus::Suspended;
    legacy.current_step_id = Some(StepId::new("start").unwrap());
    assert!(!legacy.executions.is_empty());
    store
        .create_owned_snapshot_with_admission(
            &legacy,
            "owner",
            "trusted",
            &loaded.admission.unwrap(),
        )
        .unwrap();
    drop(provider);
    drop(store);
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let provider = make_provider(reopened.clone());
    let error = provider
        .resume_session(
            &principal("owner"),
            ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.as_str().into(),
                manager_session_id: None,
            },
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "SESSION_CONTROL_UNAVAILABLE");
    assert_eq!(reopened.load(&id).unwrap(), legacy);
    drop(provider);
    drop(reopened);
    drop(locks);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn graphql_resume_survives_waiter_abort() {
    graphql_claimed_resume(true, false, None).await;
}

#[tokio::test]
async fn graphql_fresh_direct_launch_uses_durable_claim() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-claimed-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let driver: Arc<dyn StepExecutionDriver> = Arc::new(Direct);
    let factory = Arc::new(RouteFactory {
        driver: driver.clone(),
        clock: clock.clone(),
        mixed: false,
    });
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock)
            .with_execution_locks(locks)
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new("driver-v1".into(), driver)
                    .unwrap(),
            ),
    );
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let response = api.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\"}) { sessionId status } }").data(principal("owner"))).await;
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let data = response.data.into_json().unwrap();
    assert_eq!(data["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(data["executeWorkflow"]["sessionId"].as_str().unwrap()).unwrap();
    let snapshot = store.load(&id).unwrap();
    assert_eq!(snapshot.executions.len(), 1);
    assert!(
        store
            .reserve_attempt_proof(&id, "owner", &ExecutionId::new("legacy-attempt").unwrap())
            .is_err()
    );
    assert!(
        store
            .direct_route_history_matches(
                &id,
                "owner",
                &[snapshot.executions[0].execution_id.clone()],
                "driver-v1"
            )
            .unwrap()
    );
    drop(api);
    drop(provider);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert_eq!(reopened.load(&id).unwrap(), snapshot);
    assert!(
        reopened
            .reserve_attempt_proof(&id, "owner", &ExecutionId::new("after-reopen").unwrap())
            .is_err()
    );
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

struct LaunchGate(tokio::sync::mpsc::UnboundedSender<SessionId>);
impl StepExecutionDriver for LaunchGate {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.0.send(snapshot.session_id.clone()).unwrap();
            cancel.cancelled().await;
            Err(StepFailure::from("cancelled".to_owned()))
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

#[tokio::test]
async fn graphql_claimed_launch_survives_waiter_abort() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!(
        "noko-claimed-launch-abort-{}",
        uuid::Uuid::new_v4()
    ));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let driver: Arc<dyn StepExecutionDriver> = Arc::new(LaunchGate(tx));
    let factory = Arc::new(RouteFactory {
        driver: driver.clone(),
        clock: clock.clone(),
        mixed: false,
    });
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock)
            .with_execution_locks(locks)
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new("driver-v1".into(), driver)
                    .unwrap(),
            ),
    );
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let waiter = tokio::spawn(async move {
        api.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\"}) { sessionId status } }").data(principal("owner"))).await
    });
    let id = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv())
        .await
        .unwrap()
        .unwrap();
    waiter.abort();
    assert!(waiter.await.unwrap_err().is_cancelled());
    let stopped = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        provider.stop_session(&principal("owner"), stop(id.as_str(), "fixture")),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    assert_eq!(store.load(&id).unwrap().status, SessionStatus::Cancelled);
    assert!(
        store
            .reserve_attempt_proof(&id, "owner", &ExecutionId::new("legacy-attempt").unwrap())
            .is_err()
    );
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn ordinary_monitored_graphql_stop_settles_cancellation() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_runner::{
        dispatch::{AttemptExecutionContext, MonitoredNodeAdapter},
        runner::dispatch::{MonitoredConfig, MonitoredKind},
    };
    use noko_session::{AdapterError, NodeOutcome, NodePayload, ToolPolicy, ToolPolicyPreset};
    use noko_workflow::model::policy::resolve_stall_recovery;
    use std::time::Duration;

    struct Waiting(Mutex<Option<oneshot::Sender<SessionId>>>);
    impl MonitoredNodeAdapter for Waiting {
        fn execute_monitored<'a>(
            &'a self,
            _: &'a NodePayload,
            ctx: &'a AttemptExecutionContext,
        ) -> AdapterFuture<'a, NodeOutcome> {
            let id = ctx.session_envelope.session_id.clone();
            if let Some(tx) = self.0.lock().unwrap().take() {
                let _ = tx.send(id);
            }
            Box::pin(async move {
                ctx.cancel.cancelled().await;
                Err(AdapterError("cancelled".into()))
            })
        }
    }
    let root = std::env::temp_dir().join(format!("noko-monitored-stop-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let (tx, rx) = oneshot::channel();
    let driver: Arc<dyn StepExecutionDriver> = Arc::new(MonitoredDriver {
        nodes: [(
            NodeId::new("start").unwrap(),
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter: Arc::new(Waiting(Mutex::new(Some(tx)))),
                    force_read_only: false,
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
        )]
        .into(),
        clock: clock.clone(),
        receipt: Arc::new(Receipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(RouteOutput(false)),
    });
    let factory = Arc::new(RouteFactory {
        driver,
        clock: clock.clone(),
        mixed: false,
    });
    let provider = Arc::new(SqliteExecutionProvider::new(store.clone(), factory, clock));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let run_schema = schema.clone();
    let run = tokio::spawn(async move {
        run_schema.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\"}) { sessionId status } }").data(principal("owner"))).await
    });
    let id = tokio::time::timeout(Duration::from_secs(5), rx)
        .await
        .unwrap()
        .unwrap();
    let response = tokio::time::timeout(Duration::from_secs(5), schema.execute(Request::new(format!("mutation {{ stopSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}", id.as_str())).data(principal("owner")))).await.unwrap();
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    assert_eq!(
        response.data.into_json().unwrap()["stopSession"]["status"],
        "cancelled"
    );
    let _ = run.await.unwrap();
    assert_eq!(store.load(&id).unwrap().status, SessionStatus::Cancelled);
    std::fs::remove_dir_all(root).unwrap();
}
