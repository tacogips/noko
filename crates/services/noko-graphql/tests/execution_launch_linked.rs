#![cfg(unix)]
#![allow(unused_imports)]
type Principal = noko_graphql::execution::ExecutionPrincipal;
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
        ExecutionRejection, LaunchControls, LaunchLineage, SqliteExecutionProvider,
        TrustedWorkflow,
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

fn fixture() -> (Arc<SqliteStore>, SqliteExecutionProvider) {
    let root = std::env::temp_dir().join(format!("noko-linked-{}", uuid::Uuid::new_v4()));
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
    (store, provider)
}

fn anchor(provider: &SqliteExecutionProvider) -> SessionId {
    provider
        .open_call_anchor(
            &principal("owner"),
            &noko_workflow::model::WorkflowId::new("caller").unwrap(),
            "caller",
            &noko_workflow::model::WorkflowId::new("fixture").unwrap(),
        )
        .unwrap()
}

#[tokio::test]
async fn linked_child_launch_sets_parent_and_root() {
    let (store, provider) = fixture();
    let parent = anchor(&provider);
    let result = provider
        .execute_linked_workflow(
            &principal("owner"),
            LaunchLineage {
                session_id: None,
                parent: Some(parent.clone()),
            },
            input(),
            LaunchControls::default(),
        )
        .await
        .unwrap();
    let snapshot = store
        .load(&SessionId::new(result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.parent_session_id, Some(parent.clone()));
    assert_eq!(snapshot.root_session_id, parent);
}

#[tokio::test]
async fn linked_launch_rejects_foreign_parent() {
    let (_, provider) = fixture();
    let parent = anchor(&provider);
    let result = provider
        .execute_linked_workflow(
            &principal("other"),
            LaunchLineage {
                session_id: None,
                parent: Some(parent),
            },
            input(),
            LaunchControls::default(),
        )
        .await;
    assert_eq!(result.err().unwrap().code, "SESSION_NOT_FOUND");
}

#[tokio::test]
async fn linked_launch_preassigned_session_runs_to_completion() {
    let (_, provider) = fixture();
    let parent = anchor(&provider);
    let id = SessionId::new("preassigned").unwrap();
    let result = provider
        .execute_linked_workflow(
            &principal("owner"),
            LaunchLineage {
                session_id: Some(id.clone()),
                parent: Some(parent),
            },
            input(),
            LaunchControls::default(),
        )
        .await
        .unwrap();
    assert_eq!(result.session_id, id.as_str());
    assert_eq!(result.status, "completed");
}

#[tokio::test]
async fn linked_launch_preassigned_session_conflict_fails_closed() {
    let (_, provider) = fixture();
    let parent = anchor(&provider);
    let result = provider
        .execute_linked_workflow(
            &principal("owner"),
            LaunchLineage {
                session_id: Some(parent.clone()),
                parent: Some(parent),
            },
            input(),
            LaunchControls::default(),
        )
        .await;
    assert_eq!(result.err().unwrap().code, "SESSION_CONFLICT");
}

#[tokio::test]
async fn call_anchor_records_cross_workflow_result() {
    let (store, provider) = fixture();
    let parent = anchor(&provider);
    let result = provider
        .execute_linked_workflow(
            &principal("owner"),
            LaunchLineage {
                session_id: None,
                parent: Some(parent.clone()),
            },
            input(),
            LaunchControls::default(),
        )
        .await
        .unwrap();
    provider
        .close_call_anchor(&principal("owner"), &parent, &result)
        .unwrap();
    let snapshot = store.load(&parent).unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(snapshot.messages.len(), 1);
    assert_eq!(
        snapshot.messages[0].delivery_kind,
        noko_session::MessageDeliveryKind::CrossWorkflow
    );
    assert_eq!(
        snapshot.messages[0].payload["_rielaCrossWorkflow"]["sessionId"],
        result.session_id
    );
}

#[tokio::test]
async fn root_launch_unchanged_lineage() {
    let (store, provider) = fixture();
    let result = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let snapshot = store
        .load(&SessionId::new(result.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.session_id, snapshot.root_session_id);
    assert!(snapshot.parent_session_id.is_none());
}
