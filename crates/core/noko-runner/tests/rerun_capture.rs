#![cfg(unix)]

use noko_clock::FakeClock;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
        rerun::history,
    },
};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStore, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap, future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc,
};
use tokio_util::sync::CancellationToken;

struct Fixture;
impl AttachmentProjector for Fixture {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        panic!("unexpected attachment")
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
        panic!("unexpected monitored dispatch")
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        panic!("unexpected monitored publication")
    }
}
fn definition() -> WorkflowDefinition {
    WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"projection"}]}))
            .unwrap(),
    )
    .unwrap()
}
#[tokio::test]
async fn production_projection_commits_exact_inputs_after_sqlite_reopen() {
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let wf = definition();
    let workflow_value = serde_json::to_value(wf.authored()).unwrap();
    let payload_value = serde_json::to_value(&payloads).unwrap();
    let validated = DefaultValidator
        .validate_with_payloads(wf.clone(), &payloads, &context)
        .unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let driver = DispatchDriver {
        workflow: Arc::new(validated),
        nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Projection)]),
        monitored: Arc::new(Fixture),
        output: Arc::new(Fixture),
        clock: clock.clone(),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(Fixture),
        distributed: None,
    };
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let request = PreflightRequest {
        definition: wf,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let session = SessionId::new("capture").unwrap();
    let variables = json!({"secret":"do-not-duplicate"});
    WorkflowRunner::default()
        .run_sequential_with_initial_state(
            request,
            &context,
            session.clone(),
            &runtime,
            variables.clone(),
            json!({}),
        )
        .await
        .unwrap();
    drop(runtime);
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let snapshot = reopened.load(&session).unwrap();
    let input = noko_session::resolve_inbox(&snapshot, &StepId::new("n").unwrap()).unwrap();
    let evidence = &snapshot.executions[0].input_snapshot;
    assert!(history::matches(
        evidence,
        &workflow_value,
        &payload_value,
        &input,
        &variables
    ));
    assert_eq!(history::recorded_ids(evidence), Some(vec![]));
    assert!(history::verify_execution(
        &snapshot,
        0,
        &workflow_value,
        &payload_value,
        &variables
    ));
    assert!(!history::verify_execution(
        &snapshot,
        0,
        &workflow_value,
        &payload_value,
        &json!({"changed":true})
    ));
    let mut legacy = snapshot.clone();
    legacy.executions[0].input_snapshot = Value::Null;
    assert!(history::carried_inbox(&legacy, 0).is_none());
    assert!(!evidence.to_string().contains("do-not-duplicate"));
    assert!(!history::matches(
        evidence,
        &json!({"changed":true}),
        &payload_value,
        &input,
        &variables
    ));
    assert!(!history::matches(
        evidence,
        &workflow_value,
        &json!({"changed":true}),
        &input,
        &variables
    ));
    assert!(!history::matches(
        evidence,
        &workflow_value,
        &payload_value,
        &json!({"changed":true}),
        &variables
    ));
    assert!(!history::matches(
        evidence,
        &workflow_value,
        &payload_value,
        &input,
        &json!({"changed":true})
    ));
    // Seed a resumable session with two already accepted messages in reverse
    // storage order. Projection must consume their chronological order.
    let resumed_id = SessionId::new("ordered-capture").unwrap();
    let mut seeded = snapshot.clone();
    seeded.session_id = resumed_id.clone();
    seeded.root_session_id = resumed_id.clone();
    seeded.status = noko_session::SessionStatus::Suspended;
    seeded.current_step_id = Some(StepId::new("n").unwrap());
    let prior = seeded.executions[0].execution_id.clone();
    let message = |id: &str, order: u64| noko_session::WorkflowMessage {
        communication_id: noko_session::CommunicationId::new(id).unwrap(),
        from_step_id: StepId::new("n").unwrap(),
        to_step_id: StepId::new("n").unwrap(),
        source_step_execution_id: prior.clone(),
        lifecycle_status: noko_session::MessageLifecycleStatus::Delivered,
        delivery_kind: noko_session::MessageDeliveryKind::Direct,
        payload: json!({"order":order}),
        created_order: order,
        created_at: chrono::Utc::now(),
        transition_condition: None,
    };
    seeded.messages = vec![message("second", 2), message("first", 1)];
    reopened.save(&seeded).unwrap();
    let legacy_id = SessionId::new("legacy-capture").unwrap();
    let mut legacy_saved = seeded.clone();
    legacy_saved.session_id = legacy_id.clone();
    legacy_saved.root_session_id = legacy_id.clone();
    legacy_saved.executions[0].input_snapshot = Value::Null;
    reopened.save(&legacy_saved).unwrap();
    drop(reopened);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let legacy_loaded = reopened.load(&legacy_id).unwrap();
    assert_eq!(legacy_loaded.executions[0].input_snapshot, Value::Null);
    assert!(history::carried_inbox(&legacy_loaded, 0).is_none());
    let resumed_clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let runtime = SequentialRun {
        store: &reopened,
        clock: resumed_clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let request = PreflightRequest {
        definition: definition(),
        payloads: &payloads,
        fresh: false,
        resume: true,
        rerun: false,
        max_steps: Some(2),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    WorkflowRunner::default()
        .run_sequential(request, &context, resumed_id.clone(), &runtime)
        .await
        .unwrap();
    drop(runtime);
    drop(reopened);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    let ordered = reopened.load(&resumed_id).unwrap();
    assert_eq!(
        history::recorded_ids(&ordered.executions[1].input_snapshot),
        Some(vec!["first".into(), "second".into()])
    );
    assert!(history::verify_execution(
        &ordered,
        1,
        &workflow_value,
        &payload_value,
        &variables
    ));
    assert_eq!(
        history::carried_inbox(&ordered, 1)
            .unwrap()
            .iter()
            .map(|m| m.communication_id.as_str())
            .collect::<Vec<_>>(),
        vec!["first", "second"]
    );
    let mut tampered = ordered.clone();
    tampered.messages[0].payload = json!({"tampered":true});
    assert!(!history::verify_execution(
        &tampered,
        1,
        &workflow_value,
        &payload_value,
        &variables
    ));
    let mut missing = ordered;
    missing.messages.pop();
    assert!(history::carried_inbox(&missing, 1).is_none());
    let graph = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo", "nodes":[{"id":"n","kind":"projection"},{"id":"next","kind":"projection"}],
            "transitions":[{"fromStepId":"n","target":{"kind":"local","toStepId":"next"}}]
        }))
        .unwrap(),
    )
    .unwrap();
    let graph_value = serde_json::to_value(graph.authored()).unwrap();
    let graph = DefaultValidator
        .validate_with_payloads(graph, &payloads, &context)
        .unwrap();
    let mut failed = snapshot.clone();
    failed.status = noko_session::SessionStatus::Failed;
    history::attach(
        &mut failed.executions[0].input_snapshot,
        &graph_value,
        &payload_value,
        &input,
        &variables,
    );
    let mut target_execution = failed.executions[0].clone();
    target_execution.execution_id = ExecutionId::new("failed").unwrap();
    target_execution.step_id = StepId::new("next").unwrap();
    target_execution.node_id = NodeId::new("next").unwrap();
    target_execution.status = noko_session::ExecutionStatus::Failed;
    failed.executions.push(target_execution);
    let target = StepId::new("next").unwrap();
    assert_eq!(
        history::verified_prefix(&failed, &graph, &payload_value, &variables, &target)
            .unwrap()
            .len(),
        1
    );
    assert!(
        history::verified_prefix(
            &failed,
            &graph,
            &json!({"changed": true}),
            &variables,
            &target
        )
        .is_none()
    );
    let mut wrong_node = failed.clone();
    wrong_node.executions[0].node_id = NodeId::new("next").unwrap();
    assert!(
        history::verified_prefix(&wrong_node, &graph, &payload_value, &variables, &target)
            .is_none()
    );
    wrong_node = failed.clone();
    wrong_node.executions[1].node_id = NodeId::new("n").unwrap();
    assert!(
        history::verified_prefix(&wrong_node, &graph, &payload_value, &variables, &target)
            .is_none()
    );
    let source_id = SessionId::new("preserved-source").unwrap();
    failed.session_id = source_id.clone();
    failed.root_session_id = source_id.clone();
    let source_input = noko_session::resolve_inbox(&failed, &StepId::new("n").unwrap()).unwrap();
    history::attach(
        &mut failed.executions[0].input_snapshot,
        &graph_value,
        &payload_value,
        &source_input,
        &variables,
    );
    let target_input = noko_session::resolve_inbox(&failed, &target).unwrap();
    history::attach(
        &mut failed.executions[1].input_snapshot,
        &graph_value,
        &payload_value,
        &target_input,
        &variables,
    );
    reopened
        .create_owned_snapshot(&failed, "owner", "demo")
        .unwrap();
    let mut destination = failed.clone();
    destination.session_id = SessionId::new("preserved-destination").unwrap();
    destination.parent_session_id = Some(source_id.clone());
    destination.status = noko_session::SessionStatus::Created;
    destination.current_step_id = Some(target.clone());
    destination.executions.clear();
    destination.messages.clear();
    destination.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":source_id.as_str(), "parentSessionId":source_id.as_str(), "rootSessionId":source_id.as_str(), "inputReusePolicy":"source-session"})).unwrap());
    let imported = history::commit_preserved(
        &reopened,
        &failed,
        destination.clone(),
        &graph,
        &payload_value,
        &target,
        ("owner", "demo"),
    )
    .unwrap();
    assert_eq!(imported.executions.len(), 1);
    assert_eq!(
        imported.executions[0]
            .imported_execution_source()
            .unwrap()
            .unwrap()
            .execution_id,
        failed.executions[0].execution_id
    );
    assert!(
        history::commit_preserved(
            &reopened,
            &failed,
            destination.clone(),
            &graph,
            &payload_value,
            &target,
            ("owner", "demo")
        )
        .is_err()
    );
    let mut chained_source = imported.clone();
    chained_source.status = noko_session::SessionStatus::Failed;
    chained_source.executions.push(failed.executions[1].clone());
    reopened.save(&chained_source).unwrap();
    let mut second_destination = destination.clone();
    second_destination.session_id = SessionId::new("preserved-second").unwrap();
    second_destination.parent_session_id = Some(chained_source.session_id.clone());
    second_destination.recovery_lineage = Some(serde_json::from_value(json!({
        "entryMode":"rerun", "sourceSessionId":chained_source.session_id.as_str(),
        "parentSessionId":chained_source.session_id.as_str(), "rootSessionId":source_id.as_str(),
        "inputReusePolicy":"source-session"
    })).unwrap());
    let mut corrupted = chained_source.clone();
    corrupted.executions[0].input_snapshot["_rielaHistoryContract"]["inputDigest"] =
        json!("corrupted");
    assert!(
        history::commit_preserved(
            &reopened,
            &corrupted,
            second_destination.clone(),
            &graph,
            &payload_value,
            &target,
            ("owner", "demo")
        )
        .is_err()
    );
    assert!(reopened.load(&second_destination.session_id).is_err());
    let second_import = history::commit_preserved(
        &reopened,
        &chained_source,
        second_destination.clone(),
        &graph,
        &payload_value,
        &target,
        ("owner", "demo"),
    )
    .unwrap();
    assert_eq!(
        second_import.executions[0]
            .imported_execution_source()
            .unwrap()
            .unwrap()
            .session_id,
        chained_source.session_id
    );
    drop(reopened);
    let reopened = SqliteStore::from_database(schema::open(&path).unwrap());
    assert_eq!(
        reopened.load(&destination.session_id).unwrap(),
        chained_source
    );
    assert_eq!(
        reopened.load(&second_destination.session_id).unwrap(),
        second_import
    );
    failed.executions[0].input_snapshot = Value::Null;
    assert!(
        history::verified_prefix(&failed, &graph, &payload_value, &variables, &target).is_none()
    );
    assert!(!history::matches(
        &Value::Null,
        &workflow_value,
        &payload_value,
        &input,
        &variables
    ));
}

struct TestAgent;
impl noko_runner::dispatch::MonitoredNodeAdapter for TestAgent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async {
            Ok(noko_session::NodeOutcome {
                output: json!({"ok": true}),
            })
        })
    }
}
struct TestReceipt;
impl noko_runner::dispatch::BackendEventReceipt for TestReceipt {
    fn persist<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

#[tokio::test]
async fn monitored_agent_history_is_persisted_and_preservable() {
    use noko_runner::runner::dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind};
    use noko_session::{NodePayload, ToolPolicy, ToolPolicyPreset};
    use noko_workflow::model::policy::resolve_stall_recovery;
    use std::time::Duration;

    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.path().canonicalize().unwrap();
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo", "nodes":[{"id":"n","kind":"agent"},{"id":"next","kind":"agent"}],
            "transitions":[{"fromStepId":"n","target":{"kind":"local","toStepId":"next"}}]
        }))
        .unwrap(),
    )
    .unwrap();
    let workflow_value = serde_json::to_value(definition.authored()).unwrap();
    let payloads = NodePayloads::new();
    let payload_value = serde_json::to_value(&payloads).unwrap();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let workflow = DefaultValidator
        .validate_with_payloads(definition.clone(), &payloads, &context)
        .unwrap();
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let monitored = MonitoredDriver {
        nodes: BTreeMap::from([(
            NodeId::new("n").unwrap(),
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter: Arc::new(TestAgent),
                    force_read_only: false,
                },
                payload: NodePayload {
                    input: Value::Null,
                    tool_policy: ToolPolicy {
                        preset: ToolPolicyPreset::Default,
                    },
                },
                stall: resolve_stall_recovery(None, None, None, None),
                deadline: None,
                teardown_timeout: Duration::from_secs(1),
            },
        )]),
        clock: clock.clone(),
        receipt: Arc::new(TestReceipt),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Fixture),
    };
    let driver = DispatchDriver {
        workflow: Arc::new(workflow.clone()),
        nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Monitored)]),
        monitored: Arc::new(monitored),
        output: Arc::new(Fixture),
        clock: clock.clone(),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(Fixture),
        distributed: None,
    };
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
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
    let session = SessionId::new("monitored-source").unwrap();
    WorkflowRunner::default()
        .run_sequential(request, &context, session.clone(), &runtime)
        .await
        .unwrap();
    drop(runtime);
    drop(store);
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let mut source = store.load(&session).unwrap();
    assert!(history::verify_execution(
        &source,
        0,
        &workflow_value,
        &payload_value,
        &source.variables
    ));
    let target = StepId::new("next").unwrap();
    let mut failed = source.executions[0].clone();
    failed.execution_id = ExecutionId::new("failed-target").unwrap();
    failed.step_id = target.clone();
    failed.node_id = NodeId::new("next").unwrap();
    failed.status = noko_session::ExecutionStatus::Failed;
    let input = noko_session::resolve_inbox(&source, &target).unwrap();
    history::attach(
        &mut failed.input_snapshot,
        &workflow_value,
        &payload_value,
        &input,
        &source.variables,
    );
    source.executions.push(failed);
    source.status = noko_session::SessionStatus::Failed;
    source.current_step_id = Some(target.clone());
    store.save(&source).unwrap();
    let mut destination = source.clone();
    destination.session_id = SessionId::new("monitored-destination").unwrap();
    destination.parent_session_id = Some(session.clone());
    destination.status = noko_session::SessionStatus::Created;
    destination.executions.clear();
    destination.messages.clear();
    destination.recovery_lineage = Some(serde_json::from_value(json!({"entryMode":"rerun", "sourceSessionId":session.as_str(), "parentSessionId":session.as_str(), "rootSessionId":session.as_str(), "inputReusePolicy":"source-session"})).unwrap());
    history::prepare_preserved(
        &store,
        &source,
        destination,
        &workflow,
        &payload_value,
        &target,
        ("owner", "demo"),
    )
    .unwrap();
}
