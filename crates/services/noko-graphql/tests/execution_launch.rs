#![cfg(unix)]
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
        ExecutionRejection, SqliteExecutionProvider, StopSessionInput, TrustedWorkflow,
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
    SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution,
};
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
    wait_seconds: u64,
}
impl ExecutionFactory for Factory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name != "trusted" || instance.is_some() {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        Ok(TrustedWorkflow { name: "trusted".into(), definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"sleep"}], "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}]})).unwrap()).unwrap(), payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 0 })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = self.output.clone();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([
                (NodeId::new("start").unwrap(), DispatchNode::Projection),
                (
                    NodeId::new("wait").unwrap(),
                    DispatchNode::Sleep {
                        deadline: self.clock.now()
                            + std::time::Duration::from_secs(self.wait_seconds),
                    },
                ),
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
fn principal(id: &str) -> ExecutionPrincipal {
    ExecutionPrincipal {
        id: id.into(),
        locally_trusted: true,
        scope: Scope::Operate,
    }
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        workflow_name: "trusted".into(),
        runtime_variables: Some(
            noko_graphql::registry::WorkflowJsonObject::new(json!({"answer":42})).unwrap(),
        ),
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
fn stop(session: &str, workflow: &str) -> StopSessionInput {
    StopSessionInput {
        workflow_id: workflow.into(),
        session_id: session.into(),
        reason: None,
        manager_session_id: None,
    }
}
#[tokio::test]
async fn real_runner_owner_scoped_stop_is_persisted() {
    let root = std::env::temp_dir().join(format!("noko-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let (tx, rx) = oneshot::channel();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(Some(tx)))),
            wait_seconds: 60,
        }),
        clock,
    ));
    let run = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), input())
                .await
        })
    };
    let id = rx.await.unwrap();
    assert!(
        provider
            .stop_session(&principal("other"), stop(&id, "fixture"))
            .await
            .is_err()
    );
    assert!(
        provider
            .stop_session(&principal("owner"), stop(&id, "wrong"))
            .await
            .is_err()
    );
    let stopped = provider
        .stop_session(&principal("owner"), stop(&id, "fixture"))
        .await
        .unwrap();
    assert!(stopped.result.accepted);
    assert_eq!(stopped.result.status, "found");
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    let lineage = stopped.lineage.unwrap();
    assert_eq!(lineage.session_id, id);
    assert_eq!(lineage.root_session_id, id);
    assert_eq!(lineage.parent_session_id, None);
    assert_eq!(lineage.entry_mode, "resume");
    let reopened = SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap());
    let session = SessionId::new(&id).unwrap();
    assert_eq!(
        reopened
            .load_owned_snapshot(&session, "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    drop(reopened);
    let result = run.await.unwrap().unwrap();
    assert_eq!(result.session_id, id);
    assert_eq!(result.status, "cancelled");
    let session = SessionId::new(&id).unwrap();
    let (_, snapshot) = store
        .load_owned_snapshot(&session, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Cancelled);
    assert_eq!(snapshot.variables, json!({"answer":42}));
    assert!(
        store
            .load_owned_snapshot(&session, "other")
            .unwrap()
            .is_none()
    );
    assert!(
        provider
            .stop_session(&principal("owner"), stop(&id, "fixture"))
            .await
            .is_err()
    );
    drop(provider);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap());
    assert_eq!(
        reopened
            .load_owned_snapshot(&session, "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn aborted_execute_caller_does_not_orphan_live_run() {
    let root = std::env::temp_dir().join(format!("noko-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let (tx, rx) = oneshot::channel();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(Some(tx)))),
            wait_seconds: 60,
        }),
        clock,
    ));
    let run = {
        let provider = provider.clone();
        tokio::spawn(async move {
            provider
                .execute_workflow(&principal("owner"), input())
                .await
        })
    };
    let id = rx.await.unwrap();
    run.abort();
    assert!(matches!(run.await, Err(error) if error.is_cancelled()));
    let stopped = provider
        .stop_session(&principal("owner"), stop(&id, "fixture"))
        .await
        .unwrap();
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    let reopened = SqliteStore::from_database(schema::open(&root.canonicalize().unwrap()).unwrap());
    assert_eq!(
        reopened
            .load_owned_snapshot(&SessionId::new(&id).unwrap(), "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    assert!(
        provider
            .stop_session(&principal("owner"), stop(&id, "fixture"))
            .await
            .is_err()
    );
    drop(reopened);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn trusted_run_completes_and_denied_requests_do_not_launch() {
    let root = std::env::temp_dir().join(format!("noko-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(None))),
            wait_seconds: 0,
        }),
        clock,
    );
    let mut denied = input();
    denied.node_patch = Some(noko_graphql::registry::WorkflowJsonObject::new(json!({})).unwrap());
    assert_eq!(
        provider
            .execute_workflow(&principal("owner"), denied)
            .await
            .err()
            .unwrap()
            .code,
        "UNSUPPORTED_OVERRIDE"
    );
    let mut missing = input();
    missing.workflow_name = "unknown".into();
    assert_eq!(
        provider
            .execute_workflow(&principal("owner"), missing)
            .await
            .err()
            .unwrap()
            .code,
        "NOT_FOUND"
    );
    let result = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    let id = SessionId::new(&result.session_id).unwrap();
    let snapshot = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(snapshot.executions.len(), 2);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn real_resume_reopens_sqlite_and_rejects_contended_or_wrong_owner() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-resume-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    });
    let provider = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
        .with_execution_locks(registry.clone());
    let completed = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(completed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let admission = loaded.admission.unwrap();
    let mut snapshot = loaded.snapshot;
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    snapshot.session_id = id.clone();
    snapshot.root_session_id = id.clone();
    snapshot.status = SessionStatus::Suspended;
    snapshot.current_step_id = Some(StepId::new("start").unwrap());
    snapshot.executions.clear();
    let modern = snapshot.clone();
    snapshot
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoLoopOverrideVersion");
    snapshot.metadata["_nokoRecoveryWitness"]
        .as_object_mut()
        .unwrap()
        .remove("loopOverride");
    store
        .create_owned_snapshot(&snapshot, "owner", "trusted")
        .unwrap();
    drop(provider);
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let without_locks = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone());
    let provider = SqliteExecutionProvider::new(store.clone(), factory, clock)
        .with_execution_locks(registry.clone());
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        without_locks
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert!(
        provider
            .resume_session(&principal("other"), request())
            .await
            .is_err()
    );
    let mut wrong = request();
    wrong.workflow_id = "wrong".into();
    assert!(
        provider
            .resume_session(&principal("owner"), wrong)
            .await
            .is_err()
    );
    let lock = registry.acquire(id.as_str(), false).unwrap();
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert_eq!(
        store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1,
        snapshot
    );
    drop(lock);
    for alteration in 0..5 {
        let mut incompatible = modern.clone();
        let other_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
        incompatible.session_id = other_id.clone();
        incompatible.root_session_id = other_id.clone();
        match alteration {
            0 => {
                incompatible
                    .metadata
                    .as_object_mut()
                    .unwrap()
                    .remove("_nokoRecoveryWitness");
            }
            1 => incompatible.metadata["_nokoRecoveryWitness"]["definition"]["id"] = json!("drift"),
            2 => incompatible.metadata = snapshot.metadata.clone(),
            3 => {
                incompatible.metadata["_nokoLoopOverrideVersion"]["input"] = json!(1);
                incompatible.metadata["_nokoRecoveryWitness"]["loopOverride"]["input"] = json!(1);
                incompatible.metadata["_nokoRecoveryWitness"]["maxLoopIterations"] = json!(1);
            }
            _ => incompatible.metadata["_nokoRecoveryWitness"]["maxSteps"] = json!(1),
        }
        store
            .create_owned_snapshot_with_admission(&incompatible, "owner", "trusted", &admission)
            .unwrap();
        let bad = ResumeSessionInput {
            workflow_id: "fixture".into(),
            session_id: other_id.as_str().into(),
            manager_session_id: None,
        };
        assert!(
            provider
                .resume_session(&principal("owner"), bad)
                .await
                .is_err()
        );
        assert_eq!(
            store
                .load_owned_snapshot(&other_id, "owner")
                .unwrap()
                .unwrap()
                .1,
            incompatible
        );
    }
    let mut continued = snapshot.clone();
    let continued_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    continued.session_id = continued_id.clone();
    continued.root_session_id = continued_id.clone();
    store
        .create_owned_snapshot(&continued, "owner", "trusted")
        .unwrap();
    let continue_input = noko_graphql::execution::ContinueSessionInput {
        workflow_id: "fixture".into(),
        session_id: continued_id.as_str().into(),
        input: noko_graphql::registry::WorkflowJsonObject::new(
            json!({"answer": "unsafe replacement"}),
        )
        .unwrap(),
    };
    assert!(
        provider
            .continue_session(&principal("owner"), continue_input)
            .await
            .unwrap()
            .accepted
    );
    let after_continue = store
        .load_owned_snapshot(&continued_id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(after_continue.status, SessionStatus::Completed);
    assert_eq!(after_continue.variables, json!({"answer":42}));
    let result = provider
        .resume_session(&principal("owner"), request())
        .await
        .unwrap();
    assert_eq!(result.status.as_deref(), Some("completed"));
    assert_eq!(
        result.lineage.unwrap().source_step_id.as_deref(),
        Some("start")
    );
    let resumed = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(resumed.status, SessionStatus::Completed);
    assert_eq!(resumed.executions.len(), 2);
    assert_eq!(
        resumed.recovery_lineage.unwrap().source_step_id.as_deref(),
        Some("start")
    );
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    drop(without_locks);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn resumed_runner_survives_waiter_abort_and_can_be_stopped() {
    use noko_graphql::execution::ResumeSessionInput;
    use noko_retention::exec_lock::SessionExecutionLockRegistry;
    let root = std::env::temp_dir().join(format!("noko-resume-cancel-{}", uuid::Uuid::new_v4()));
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
    let quick = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    });
    let seed = SqliteExecutionProvider::new(store.clone(), quick, clock.clone())
        .with_execution_locks(registry.clone());
    let finished = seed
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(finished.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let mut snapshot = loaded.snapshot;
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    snapshot.session_id = id.clone();
    snapshot.root_session_id = id.clone();
    snapshot.status = SessionStatus::Suspended;
    snapshot.current_step_id = Some(StepId::new("start").unwrap());
    snapshot.executions.clear();
    store
        .create_owned_snapshot_with_admission(
            &snapshot,
            "owner",
            "trusted",
            &loaded.admission.unwrap(),
        )
        .unwrap();
    let (tx, rx) = oneshot::channel();
    let slow = Arc::new(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(Some(tx)))),
        wait_seconds: 60,
    });
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), slow, clock)
            .with_execution_locks(registry.clone()),
    );
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    let run = {
        let provider = provider.clone();
        let request = request();
        tokio::spawn(async move { provider.resume_session(&principal("owner"), request).await })
    };
    assert_eq!(rx.await.unwrap(), id.as_str());
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    run.abort();
    assert!(registry.acquire(id.as_str(), false).is_err());
    let stopped = provider
        .stop_session(&principal("owner"), stop(id.as_str(), "fixture"))
        .await
        .unwrap();
    assert_eq!(stopped.status.as_deref(), Some("cancelled"));
    assert_eq!(
        store
            .load_owned_snapshot(&id, "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    drop(seed);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}

struct LocalRouteFactory(Factory);
impl ExecutionFactory for LocalRouteFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.0.resolve(name, instance)?;
        trusted.definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
            "id":"fixture",
            "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"sleep"}],
            "loop":{"gates":[{"id":"review","stepId":"start"}]},
            "transitions":[
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"primary"}},
                {"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"secondary"}}
            ]
        })).unwrap()).unwrap();
        Ok(trusted)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        self.0.driver(workflow, _payloads)
    }
}

#[tokio::test]
async fn local_routes_graphql_owner_snapshot_and_resume() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery, ResumeSessionInput};
    use noko_retention::exec_lock::SessionExecutionLockRegistry;

    let root = std::env::temp_dir().join(format!("noko-local-route-{}", uuid::Uuid::new_v4()));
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
    let factory = Arc::new(LocalRouteFactory(Factory {
        clock: clock.clone(),
        output: Arc::new(Output(Mutex::new(None))),
        wait_seconds: 0,
    }));
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
            .with_execution_locks(registry.clone())
            .with_local_routes(),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let execute = schema.execute(Request::new(
        "mutation { executeWorkflow(input: {workflowName: \"trusted\", runtimeVariables: {primary: true, secondary: false, answer: 42}, maxSteps: 2}) { sessionId status } }"
    ).data(principal("owner"))).await;
    assert!(execute.errors.is_empty(), "{:?}", execute.errors);
    let result = execute.data.into_json().unwrap();
    assert_eq!(result["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(result["executeWorkflow"]["sessionId"].as_str().unwrap()).unwrap();
    let query = format!(
        "{{ workflowExecution(workflowExecutionId: \"{}\") {{ session {{ sessionId transitions {{ when }} }} }} }}",
        id.as_str()
    );
    let owner = schema
        .execute(Request::new(&query).data(principal("owner")))
        .await;
    assert!(owner.errors.is_empty(), "{:?}", owner.errors);
    assert_eq!(
        owner.data.into_json().unwrap()["workflowExecution"]["session"]["transitions"],
        json!([{"when":"primary"},{"when":null}])
    );
    let other = schema
        .execute(Request::new(&query).data(principal("other")))
        .await;
    assert!(other.errors.is_empty(), "{:?}", other.errors);
    assert_eq!(
        other.data.into_json().unwrap()["workflowExecution"],
        Value::Null
    );
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert!(
        reopened
            .load_owned_snapshot(&id, "other")
            .unwrap()
            .is_none()
    );
    let loaded = reopened
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    let snapshot = loaded.snapshot;
    assert!(
        reopened
            .review_receipt(&id, &snapshot.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    assert_eq!(snapshot.messages.len(), 1);
    let message = &snapshot.messages[0];
    assert_eq!(message.from_step_id.as_str(), "start");
    assert_eq!(message.to_step_id.as_str(), "wait");
    assert_eq!(
        message.source_step_execution_id,
        snapshot.executions[0].execution_id
    );
    assert_eq!(
        message.payload,
        json!({"primary":true,"secondary":false,"answer":42,"_rielaInput":{"communicationIds":[],"messages":[],"sourceStepIds":[],"stepId":"start","workflowExecutionId":id.as_str()}})
    );
    let mut suspended = snapshot.clone();
    let resumed_id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    suspended.session_id = resumed_id.clone();
    suspended.root_session_id = resumed_id.clone();
    suspended.status = SessionStatus::Suspended;
    suspended.current_step_id = Some(StepId::new("start").unwrap());
    suspended.executions.clear();
    suspended.messages.clear();
    suspended.variables = json!({"primary":false,"secondary":true,"answer":42});
    store
        .create_owned_snapshot_with_admission(
            &suspended,
            "owner",
            "trusted",
            &loaded.admission.unwrap(),
        )
        .unwrap();
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: resumed_id.as_str().into(),
        manager_session_id: None,
    };
    let wrong_mode = SqliteExecutionProvider::new(store.clone(), factory, clock)
        .with_execution_locks(registry.clone());
    assert!(
        wrong_mode
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    assert!(
        provider
            .resume_session(&principal("other"), request())
            .await
            .is_err()
    );
    assert_eq!(
        store
            .load_owned_snapshot(&resumed_id, "owner")
            .unwrap()
            .unwrap()
            .1,
        suspended
    );
    assert_eq!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .unwrap()
            .status
            .as_deref(),
        Some("completed")
    );
    let resumed = reopened
        .load_owned_snapshot(&resumed_id, "owner")
        .unwrap()
        .unwrap()
        .1;
    assert!(
        reopened
            .review_receipt(&resumed_id, &resumed.executions[0].execution_id)
            .unwrap()
            .is_some()
    );
    assert_eq!(
        resumed.executions[0]
            .selected_transition_label()
            .unwrap()
            .as_str(),
        "secondary"
    );
    assert_eq!(resumed.messages.len(), 1);
    assert_eq!(resumed.messages[0].payload["secondary"], true);
    drop(schema);
    drop(provider);
    drop(wrong_mode);
    drop(reopened);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}
