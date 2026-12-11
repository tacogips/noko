#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
        ExecutionRejection, LaunchControls, ResumeSessionInput, SqliteExecutionProvider,
        StopSessionInput, TrustedWorkflow,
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

#[path = "execution_launch/resume_fixture_support.rs"]
mod resume_fixture_support;

struct Output;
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
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        if step.step.id.as_str() == "start" {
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
fn principal(id: &str) -> Principal {
    ExecutionPrincipal::for_test(id, Scope::Operate, true)
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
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

fn setup(
    wait_seconds: u64,
) -> (
    std::path::PathBuf,
    Arc<SqliteStore>,
    Arc<SqliteExecutionProvider>,
) {
    let root = std::env::temp_dir().join(format!("noko-controls-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ),
    );
    let provider = Arc::new(
        SqliteExecutionProvider::new(
            store.clone(),
            Arc::new(Factory {
                clock: clock.clone(),
                output: Arc::new(Output),
                wait_seconds,
            }),
            clock,
        )
        .with_execution_locks(locks),
    );
    (root, store, provider)
}

#[tokio::test]
async fn controlled_launch_reports_session_id_before_completion() {
    let (root, store, provider) = setup(60);
    let cancel = tokio_util::sync::CancellationToken::new();
    let (tx, rx) = oneshot::channel();
    let run = {
        let provider = provider.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            provider
                .execute_controlled_workflow(
                    &principal("owner"),
                    input(),
                    None,
                    LaunchControls {
                        cancel: Some(cancel),
                        session_started: Some(tx),
                    },
                )
                .await
        })
    };
    let id = rx.await.unwrap();
    assert!(!run.is_finished());
    cancel.cancel();
    assert_eq!(run.await.unwrap().unwrap().session_id, id);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn controlled_launch_parent_cancel_persists_cancelled() {
    let (root, store, provider) = setup(60);
    let cancel = tokio_util::sync::CancellationToken::new();
    let (tx, rx) = oneshot::channel();
    let run = {
        let provider = provider.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            provider
                .execute_controlled_workflow(
                    &principal("owner"),
                    input(),
                    None,
                    LaunchControls {
                        cancel: Some(cancel),
                        session_started: Some(tx),
                    },
                )
                .await
        })
    };
    let id = rx.await.unwrap();
    cancel.cancel();
    assert_eq!(run.await.unwrap().unwrap().status, "cancelled");
    assert_eq!(
        store
            .load_owned_snapshot(&SessionId::new(id).unwrap(), "owner")
            .unwrap()
            .unwrap()
            .1
            .status,
        SessionStatus::Cancelled
    );
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn default_controls_behave_like_execute_workflow() {
    let (root, store, provider) = setup(0);
    let ordinary = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let controlled = provider
        .execute_controlled_workflow(
            &principal("owner"),
            input(),
            None,
            LaunchControls::default(),
        )
        .await
        .unwrap();
    assert_eq!(ordinary.status, controlled.status);
    assert_eq!(ordinary.exit_code, controlled.exit_code);
    let a = store
        .load_owned_snapshot(&SessionId::new(ordinary.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap()
        .1;
    let b = store
        .load_owned_snapshot(&SessionId::new(controlled.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap()
        .1;
    assert_eq!(a.status, b.status);
    assert_eq!(a.variables, b.variables);
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn controlled_resume_keeps_recovery_gate_closed() {
    witness_gate_positive_and_negative().await;
}

#[tokio::test]
async fn stop_session_cancels_child_without_cancelling_parent() {
    let (root, store, provider) = setup(60);
    let parent = tokio_util::sync::CancellationToken::new();
    let (tx, rx) = oneshot::channel();
    let run = {
        let provider = provider.clone();
        let parent = parent.clone();
        tokio::spawn(async move {
            provider
                .execute_controlled_workflow(
                    &principal("owner"),
                    input(),
                    None,
                    LaunchControls {
                        cancel: Some(parent),
                        session_started: Some(tx),
                    },
                )
                .await
        })
    };
    let id = rx.await.unwrap();
    provider
        .stop_session(
            &principal("owner"),
            StopSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.clone(),
                reason: None,
                manager_session_id: None,
            },
        )
        .await
        .unwrap();
    assert!(!parent.is_cancelled());
    assert_eq!(run.await.unwrap().unwrap().status, "cancelled");
    assert_eq!(
        store.load(&SessionId::new(id).unwrap()).unwrap().status,
        SessionStatus::Cancelled
    );
    drop(provider);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn controlled_resume_reports_id_and_parent_cancel_persists() {
    witness_gate_positive_and_negative().await;
}

async fn witness_gate_positive_and_negative() {
    use resume_fixture_support::{Driver, FixtureFactory, provider, suspend};
    let (root, store, _) = setup(0);
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    let locks = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ),
    );
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let factory = Arc::new(FixtureFactory {
        driver: Arc::new(Driver {
            signal: Mutex::new(None),
            wait: false,
        }),
        clock: clock.clone(),
        local: false,
    });
    let initial_provider = provider(store.clone(), factory.clone(), locks.clone());
    let mut request = input();
    request.max_steps = Some(3);
    let completed = initial_provider
        .execute_workflow(&principal("owner"), request)
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(completed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let suspended = suspend(
        &store,
        &locks,
        &factory,
        loaded.snapshot,
        &loaded.admission.unwrap(),
    )
    .await;
    let id = suspended.session_id.clone();
    let mut missing_witness = suspended.clone();
    missing_witness
        .metadata
        .as_object_mut()
        .unwrap()
        .remove("_nokoRecoveryWitness");
    assert!(suspended.metadata.get("_nokoRecoveryWitness").is_some());
    store.save(&missing_witness).unwrap();
    let waiting_factory = Arc::new(FixtureFactory {
        driver: Arc::new(Driver {
            signal: Mutex::new(None),
            wait: true,
        }),
        clock,
        local: false,
    });
    let provider = Arc::new(provider(store.clone(), waiting_factory, locks.clone()));
    let (rejected_tx, rejected_rx) = oneshot::channel();
    let rejection = provider
        .resume_controlled(
            &principal("owner"),
            ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.as_str().into(),
                manager_session_id: None,
            },
            LaunchControls {
                cancel: None,
                session_started: Some(rejected_tx),
            },
        )
        .await
        .err()
        .unwrap();
    assert_eq!(rejection.code, "SESSION_CONTROL_UNAVAILABLE");
    assert!(rejected_rx.await.is_err());
    assert_eq!(store.load(&id).unwrap(), missing_witness);
    store.save(&suspended).unwrap();
    let cancel = tokio_util::sync::CancellationToken::new();
    let (tx, rx) = oneshot::channel();
    let run = {
        let provider = provider.clone();
        let cancel = cancel.clone();
        let id = id.clone();
        tokio::spawn(async move {
            provider
                .resume_controlled(
                    &principal("owner"),
                    ResumeSessionInput {
                        workflow_id: "fixture".into(),
                        session_id: id.as_str().into(),
                        manager_session_id: None,
                    },
                    LaunchControls {
                        cancel: Some(cancel),
                        session_started: Some(tx),
                    },
                )
                .await
        })
    };
    assert_eq!(rx.await.unwrap(), id.as_str());
    cancel.cancel();
    assert_eq!(
        run.await.unwrap().unwrap().status.as_deref(),
        Some("cancelled")
    );
    assert_eq!(store.load(&id).unwrap().status, SessionStatus::Cancelled);
    drop(provider);
    drop(initial_provider);
    drop(store);
    drop(locks);
    std::fs::remove_dir_all(root).unwrap();
}
