#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

#[path = "execution_launch/callfree_resume.rs"]
mod callfree_resume;
#[path = "execution_launch/claimed_suspension.rs"]
mod claimed_suspension;
#[path = "execution_launch/git_resume.rs"]
mod git_resume;

#[path = "execution_launch/recovery_fence.rs"]
mod recovery_fence;
#[path = "execution_launch/resume_fixture_support.rs"]
mod resume_fixture_support;
#[path = "execution_launch/resume_fixtures.rs"]
mod resume_fixtures;
#[path = "execution_launch/route_history.rs"]
mod route_history;
#[path = "execution_launch/serve_resume.rs"]
mod serve_resume;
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
        if !matches!(name, "trusted" | "pool") || instance.is_some() {
            return Err(ExecutionRejection {
                code: "NOT_FOUND".into(),
                message: "Unknown workflow".into(),
            });
        }
        let mut workflow = json!({"id":"fixture", "nodes":[{"id":"start","kind":"projection"},{"id":"wait","kind":"sleep"}], "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}]});
        if name == "pool" {
            workflow["defaults"] = json!({"autonomousPool": {"enabled": true}});
        }
        Ok(TrustedWorkflow {
            name: name.into(),
            definition: WorkflowDefinition::materialize(serde_json::from_value(workflow).unwrap())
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
fn stop(session: &str, workflow: &str) -> StopSessionInput {
    StopSessionInput {
        workflow_id: workflow.into(),
        session_id: session.into(),
        reason: None,
        manager_session_id: None,
    }
}

#[tokio::test]
async fn endpoint_rejects_direct_run_with_enabled_pool() {
    let root = std::env::temp_dir().join(format!("noko-pool-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let (tx, _rx) = oneshot::channel();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = SqliteExecutionProvider::new(
        store,
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(Some(tx)))),
            wait_seconds: 60,
        }),
        clock,
    );
    let mut request = input();
    request.workflow_name = "pool".into();
    let error = provider
        .execute_workflow(&principal("owner"), request)
        .await
        .err()
        .expect("enabled pool must be rejected");
    assert_eq!(error.code, "INVALID_EXECUTION");
    assert!(error.message.contains("only available under noko serve"));
    std::fs::remove_dir_all(root).unwrap();
}
#[tokio::test]
async fn serve_launch_rejects_disabled_topic_and_deferred_autonomy() {
    let root = std::env::temp_dir().join(format!("noko-topic-launch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let (tx, _rx) = oneshot::channel();
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let provider = SqliteExecutionProvider::new(
        store,
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(Some(tx)))),
            wait_seconds: 60,
        }),
        clock,
    );
    let mut request = input();
    request.topic = Some("topic:disabled".into());
    let error = provider
        .execute_serve_workflow_with_options(
            &principal("owner"),
            request,
            Default::default(),
            Default::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "TOPIC_POOL_NOT_ENABLED");
    let mut request = input();
    request.workflow_name = "pool".into();
    let error = provider
        .execute_serve_workflow_with_options(
            &principal("owner"),
            request,
            Default::default(),
            Default::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "AUTONOMY_NOT_AVAILABLE");
    assert_eq!(
        error.message,
        "autonomous pools are not available in this release"
    );
    std::fs::remove_dir_all(root).unwrap();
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
    let rejection = provider
        .execute_workflow(&principal(""), input())
        .await
        .err()
        .unwrap();
    assert_eq!(rejection.code, "INVALID_EXECUTION");
    assert_eq!(rejection.message, "Owner identity is required");
    store
        .transaction(|tx| {
            for table in [
                "workflow_runtime_snapshots",
                "workflow_runtime_executions",
                "workflow_execution_owners",
            ] {
                let count: i64 = tx
                    .connection()
                    .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                        row.get(0)
                    })
                    .unwrap();
                assert_eq!(count, 0, "unexpected persisted rows in {table}");
            }
            Ok(())
        })
        .unwrap();
    let mut denied = input();
    denied.bot_id = Some("bot".into());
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
async fn graphql_default_timeout_fails_hanging_sleep_and_persists_admission() {
    use async_graphql::{EmptySubscription, Request, Schema};
    use noko_graphql::execution::{ExecutionMutation, ExecutionQuery};
    use noko_session::model::FailureKind;
    use std::time::Duration;

    let root = std::env::temp_dir().join(format!("noko-default-timeout-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let (started, session_id) = oneshot::channel();
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(Factory {
            clock: clock.clone(),
            output: Arc::new(Output(Mutex::new(Some(started)))),
            wait_seconds: 60,
        }),
        clock,
    ));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    for invalid in [0, -1] {
        let query = format!(
            "mutation {{ executeWorkflow(input: {{workflowName: \"trusted\", defaultTimeoutMs: {invalid}}}) {{ sessionId }} }}"
        );
        assert!(
            !schema
                .execute(Request::new(query).data(principal("owner")))
                .await
                .errors
                .is_empty()
        );
    }
    let result = tokio::time::timeout(Duration::from_secs(5), schema.execute(Request::new(
        "mutation { executeWorkflow(input: {workflowName: \"trusted\", maxSteps: 2, defaultTimeoutMs: 100}) { sessionId status } }"
    ).data(principal("owner")))).await.unwrap();
    assert_eq!(result.errors.len(), 1);
    assert_eq!(result.errors[0].message, "Workflow execution failed");
    let id = SessionId::new(session_id.await.unwrap()).unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&id, "owner")
        .unwrap()
        .unwrap();
    assert_eq!(loaded.admission.unwrap()["defaultTimeoutMs"], 100);
    assert_eq!(loaded.snapshot.status, SessionStatus::Failed);
    assert_eq!(
        loaded.snapshot.executions.last().unwrap().failure_kind,
        Some(FailureKind::NodeTimeout)
    );
    std::fs::remove_dir_all(root).unwrap();
}
