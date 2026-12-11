#![cfg(unix)]

use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use chrono::Utc;
use noko_clock::FakeClock;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{SequentialRun, SequentialRunError, StagedStepOutput, StepExecutionDriver},
        local_routes::{LocalRouteError, LocalRoutePublisher},
    },
};
use noko_session::{
    AdapterFuture, Attachment, AttachmentProjector, ExecutionStatus, FailureKind,
    MessageDeliveryKind, MessageLifecycleStatus, NodeOutcome, NodePayload, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution,
    StoreError, ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use tempfile::TempDir;
use tokio_util::sync::CancellationToken;

fn definition(changed: bool) -> WorkflowDefinition {
    let proof = if changed { "changed" } else { "confirmed" };
    WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id": "fixture",
        "nodes": [
            {"id":"start", "kind":"agent", "jsonSchema":{
                "type":"object", "required":["verdict","primary"],
                "additionalProperties":false,
                "properties":{"verdict":{"type":"string"},"primary":{"type":"boolean"}}
            }},
            {"id":"finish", "kind":"projection"}
        ],
        "transitions": [
            {"fromStepId":"start","target":{"kind":"local","toStepId":"finish","label":"primary"}},
            {"fromStepId":"start","target":{"kind":"local","toStepId":"finish",
                "label":"reviewed", "condition":format!("payload.verdict == \"{proof}\"")}}
        ]
    })).unwrap()).unwrap()
}

struct Agent {
    calls: Arc<AtomicUsize>,
    output: Value,
}
impl MonitoredNodeAdapter for Agent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {
            Ok(NodeOutcome {
                output: self.output.clone(),
            })
        })
    }
}

struct NoLegacyOutput;
impl MonitoredOutput for NoLegacyOutput {
    fn validate_and_stage(&self, _: &ValidatedStep, _: Value) -> Result<StagedStepOutput, String> {
        panic!("the monitored adapter must stage through the bound local publisher")
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        panic!("the monitored adapter must publish through the bound local publisher")
    }
}

struct UnusedHost;
impl BackendEventReceipt for UnusedHost {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!("the synthetic adapter never emits an event")
    }
}
impl AttachmentProjector for UnusedHost {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!("this workflow uses no plugin or attachment")
    }
}

struct Harness {
    root: TempDir,
    clock: Arc<FakeClock>,
    calls: Arc<AtomicUsize>,
    payloads: NodePayloads,
    catalog: PluginCatalog,
}

impl Harness {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            root,
            clock: Arc::new(FakeClock::new(Utc::now())),
            calls: Arc::new(AtomicUsize::new(0)),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
        }
    }

    fn open(&self) -> SqliteStore {
        SqliteStore::from_database(schema::open(&self.root.path().canonicalize().unwrap()).unwrap())
    }

    fn context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.catalog,
            actions: &[],
        }
    }

    fn driver_definition(&self, definition: WorkflowDefinition, output: Value) -> DispatchDriver {
        self.unbound_driver(definition, output)
            .with_local_routes(&self.payloads)
            .unwrap()
    }

    fn unbound_driver(&self, definition: WorkflowDefinition, output: Value) -> DispatchDriver {
        let node = NodeId::new("start").unwrap();
        let workflow = DefaultValidator
            .validate_with_payloads(definition, &self.payloads, &self.context())
            .unwrap();
        DispatchDriver {
            workflow: Arc::new(workflow),
            nodes: BTreeMap::from([
                (node.clone(), DispatchNode::Monitored),
                (NodeId::new("finish").unwrap(), DispatchNode::Projection),
            ]),
            monitored: Arc::new(MonitoredDriver {
                nodes: BTreeMap::from([(
                    node,
                    MonitoredConfig {
                        kind: MonitoredKind::Agent {
                            adapter: Arc::new(Agent {
                                calls: self.calls.clone(),
                                output,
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
                receipt: Arc::new(UnusedHost),
                observer: None,
                follow_up: None,
                workspace_probe: None,
                output: Arc::new(NoLegacyOutput),
            }),
            output: Arc::new(NoLegacyOutput),
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(UnusedHost),
            distributed: None,
        }
    }

    async fn run(
        &self,
        store: &dyn SessionStore,
        session: &SessionId,
        changed: bool,
        resume: bool,
        output: Value,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        self.run_definition(store, session, definition(changed), resume, output)
            .await
    }

    async fn run_definition(
        &self,
        store: &dyn SessionStore,
        session: &SessionId,
        definition: WorkflowDefinition,
        resume: bool,
        output: Value,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        let driver = self.driver_definition(definition.clone(), output);
        WorkflowRunner::default()
            .run_sequential(
                PreflightRequest {
                    definition,
                    payloads: &self.payloads,
                    fresh: !resume,
                    resume,
                    rerun: false,
                    max_steps: Some(2),
                    max_loop_iterations: 0,
                    stall_recovery: None,
                    supports_live_cross_workflow: false,
                },
                &self.context(),
                session.clone(),
                &SequentialRun {
                    store,
                    clock: self.clock.clone(),
                    driver: &driver,
                    observers: &[],
                    cancel: CancellationToken::new(),
                    default_step_timeout_ms: None,
                },
            )
            .await
    }
}

struct InterruptedCompletion<'a>(&'a SqliteStore);
impl SessionStore for InterruptedCompletion<'_> {
    fn load(&self, session: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.0.load(session)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        if snapshot
            .executions
            .first()
            .is_some_and(|step| step.status == ExecutionStatus::Completed)
        {
            assert_eq!(
                snapshot.current_step_id.as_ref().unwrap().as_str(),
                "finish"
            );
            assert_eq!(snapshot.messages.len(), 1);
            assert_eq!(
                snapshot.executions[0]
                    .selected_transition_label()
                    .unwrap()
                    .as_str(),
                "reviewed"
            );
            return Err(StoreError::Backend("fixture interrupted completion".into()));
        }
        self.0.save(snapshot)
    }
}

#[tokio::test]
async fn local_publisher_recovers_selected_label_and_one_message_in_sqlite() {
    let harness = Harness::new();
    let session = SessionId::new("fixture-local").unwrap();
    let output = json!({
        "when": {"primary": false, "reviewed": true},
        "completionPassed": true,
        "payload": {"primary": true, "verdict": "confirmed"}
    });
    {
        let store = harness.open();
        assert!(matches!(
            harness
                .run(
                    &InterruptedCompletion(&store),
                    &session,
                    false,
                    false,
                    output
                )
                .await,
            Err(SequentialRunError::Store(_))
        ));
    }
    {
        let store = harness.open();
        let pending = store.load(&session).unwrap();
        assert!(pending.messages.is_empty());
        let execution = &pending.executions[0];
        assert_eq!(execution.status, ExecutionStatus::Running);
        assert!(execution.selected_transition_label().is_none());
        assert!(execution.pending_route_publication().is_some());
        let accepted = json!({"primary":true,"verdict":"confirmed"});
        assert_eq!(execution.accepted_output.as_ref(), Some(&accepted));
        assert_eq!(
            execution.output_digest.as_deref(),
            Some(noko_runner::runner::rerun::history::commitment(&accepted).as_str())
        );
        assert!(matches!(
            harness.run(&store, &session, true, true, Value::Null).await,
            Err(SequentialRunError::Publication(_))
        ));
        assert_eq!(store.load(&session).unwrap(), pending);
        let complete = harness
            .run(&store, &session, false, true, Value::Null)
            .await
            .unwrap();
        assert_eq!(complete.status, SessionStatus::Completed);
        assert_eq!(complete.executions[0].execution_id, execution.execution_id);
    }
    let saved = harness.open().load(&session).unwrap();
    assert_eq!(harness.calls.load(Ordering::SeqCst), 1);
    let [source, sink] = saved.executions.as_slice() else {
        panic!("expected source and sink")
    };
    assert_eq!(
        source.selected_transition_label().unwrap().as_str(),
        "reviewed"
    );
    assert!(source.pending_route_publication().is_none());
    assert!(sink.selected_transition_label().is_none());
    let [message] = saved.messages.as_slice() else {
        panic!("expected one message")
    };
    assert_eq!(
        message.communication_id.as_str(),
        format!("local-route-{}", source.execution_id)
    );
    assert_eq!(
        source.output_digest.as_deref(),
        Some(noko_runner::runner::rerun::history::commitment(&message.payload).as_str())
    );
    assert_eq!(source.accepted_output.as_ref(), Some(&message.payload));
    assert_eq!(message.delivery_kind, MessageDeliveryKind::Direct);
    assert_eq!(message.lifecycle_status, MessageLifecycleStatus::Delivered);
    assert_eq!(message.from_step_id, source.step_id);
    assert_eq!(message.to_step_id, sink.step_id);
    assert_eq!(message.source_step_execution_id, source.execution_id);
    assert_eq!(
        message.payload,
        json!({"primary":true,"verdict":"confirmed"})
    );
    assert_eq!(
        sink.accepted_output.as_ref().unwrap()["_rielaInput"]["messages"][0]["payload"],
        message.payload
    );
}

#[tokio::test]
async fn local_publisher_rejects_schema_defects_and_ambiguous_matches_before_staging() {
    let harness = Harness::new();
    for (name, output) in [
        (
            "bad-schema",
            json!({"when":{"reviewed":true},"primary":true,"verdict":7}),
        ),
        (
            "multiple",
            json!({"when":{"primary":true,"reviewed":true},
            "payload":{"primary":false,"verdict":"confirmed"}}),
        ),
        (
            "incomplete",
            json!({"when":{"primary":true},"completionPassed":false,
            "payload":{"primary":true,"verdict":"confirmed"}}),
        ),
    ] {
        let store = harness.open();
        let session = SessionId::new(name).unwrap();
        assert!(matches!(
            harness.run(&store, &session, false, false, output).await,
            Err(SequentialRunError::Step(e)) if e.kind == FailureKind::InvalidOutput
        ));
        let saved = store.load(&session).unwrap();
        assert_eq!(saved.status, SessionStatus::Failed);
        assert!(saved.messages.is_empty());
        let [step] = saved.executions.as_slice() else {
            panic!("only the rejected step ran")
        };
        assert!(step.accepted_output.is_none());
        assert!(step.pending_route_publication().is_none());
        assert!(step.selected_transition_label().is_none());
    }
}

#[tokio::test]
async fn explicit_condition_can_reject_a_true_routing_flag() {
    let harness = Harness::new();
    let store = harness.open();
    let session = SessionId::new("false-condition").unwrap();
    let output = json!({"when":{"primary":false,"reviewed":true},
        "payload":{"primary":true,"verdict":"declined"}});
    let completed = harness
        .run(&store, &session, false, false, output)
        .await
        .unwrap();
    assert_eq!(completed.status, SessionStatus::Completed);
    assert_eq!(completed.executions.len(), 1);
    assert!(
        completed.executions[0]
            .selected_transition_label()
            .is_none()
    );
    assert!(completed.messages.is_empty());
}

fn fanout_definition() -> WorkflowDefinition {
    WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"fixture", "nodes":[{"id":"start","kind":"agent"},{"id":"branch","kind":"projection"},{"id":"finish","kind":"projection"}],
        "transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"branch","joinStepId":"finish","fanoutDecl":{"groupId":"wave","itemsFrom":"/items"}}}]
    })).unwrap()).unwrap()
}

#[test]
fn unsupported_fanout_is_rejected_when_binding_local_routes() {
    let harness = Harness::new();
    for (field, value, reason) in [
        (
            "writeOwnership",
            json!({"mode":"read-only"}),
            "write_ownership_read_only_violated",
        ),
        ("concurrency", json!(2), "concurrency_requires_read_only"),
    ] {
        let mut authored = json!({
            "id":"fixture", "nodes":[{"id":"start","kind":"agent"},{"id":"branch","kind":"projection"},{"id":"finish","kind":"projection"}],
            "transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"branch","joinStepId":"finish","fanoutDecl":{"groupId":"wave","itemsFrom":"/items"}}}]
        });
        let target = &mut authored["transitions"][0]["target"];
        target["fanoutDecl"][field] = value;
        let definition =
            WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
        let driver = harness.unbound_driver(definition, Value::Null);
        let direct = LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads);
        assert!(
            matches!(direct, Err(LocalRouteError::UnsupportedFanout { ref step, reason: actual, ref detail }) if step == "start" && actual == reason && detail.contains("node 'branch'")),
            "direct binding: {field}"
        );
        let bound = driver.with_local_routes(&harness.payloads);
        assert!(
            matches!(bound, Err(LocalRouteError::UnsupportedFanout { ref step, reason: actual, ref detail }) if step == "start" && actual == reason && detail.contains("node 'branch'")),
            "driver binding: {field}"
        );
    }
    let mut authored = serde_json::to_value(fanout_definition().authored()).unwrap();
    authored["transitions"][0]["target"]["externalWorkflowId"] = json!("remote");
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
    let driver = harness.unbound_driver(definition, Value::Null);
    assert!(LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads).is_ok());
    assert!(driver.with_local_routes(&harness.payloads).is_ok());

    for (field, value) in [
        (
            "dependencies",
            json!({"branchIdFrom":"/id","dependsOnFrom":"/depends"}),
        ),
        ("itemVariable", json!("item")),
        ("includeStepOutputs", json!(["start"])),
    ] {
        let mut authored = serde_json::to_value(fanout_definition().authored()).unwrap();
        authored["transitions"][0]["target"]["fanoutDecl"][field] = value;
        let definition =
            WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
        let driver = harness.unbound_driver(definition, Value::Null);
        assert!(
            LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads).is_ok(),
            "direct binding: {field}"
        );
        assert!(
            driver.with_local_routes(&harness.payloads).is_ok(),
            "driver binding: {field}"
        );
    }
    let mut authored = serde_json::to_value(fanout_definition().authored()).unwrap();
    authored["transitions"][0]["target"]["fanoutDecl"]["concurrency"] = json!(1);
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
    let driver = harness.unbound_driver(definition, Value::Null);
    assert!(LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads).is_ok());
    assert!(driver.with_local_routes(&harness.payloads).is_ok());
}

#[test]
fn unrelated_fanout_rejection_carries_no_read_only_detail() {
    let harness = Harness::new();
    let mut authored = serde_json::to_value(fanout_definition().authored()).unwrap();
    authored["transitions"][0]["target"]["fanoutDecl"]["writeOwnership"] =
        json!({"mode":"isolated-workspace"});
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
    let driver = harness.unbound_driver(definition, Value::Null);
    let error = LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads)
        .err()
        .unwrap();
    assert_eq!(
        error.to_string(),
        "fanout route is unsupported by local publication: isolated_workspace_unsupported"
    );
}

#[test]
fn parallel_fanout_with_read_only_metadata_is_admitted() {
    let harness = Harness::new();
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"fixture",
        "nodes":[
            {"id":"start","kind":"agent"},
            {"id":"branch","kind":"agent", "agentSandbox":"read-only",
             "agentToolPolicy":{"preset":"none"}},
            {"id":"finish","kind":"projection"}
        ],
        "transitions":[
            {"fromStepId":"start","target":{"kind":"fanout","targetStepId":"branch",
                "joinStepId":"finish","fanoutDecl":{"groupId":"wave","itemsFrom":"/items","concurrency":2}}},
            {"fromStepId":"branch","target":{"kind":"local","toStepId":"finish"}}
        ]
    })).unwrap()).unwrap();
    let driver = harness.unbound_driver(definition, Value::Null);
    assert!(LocalRoutePublisher::new(Arc::clone(&driver.workflow), &harness.payloads).is_ok());
    assert!(driver.with_local_routes(&harness.payloads).is_ok());
}

struct InterruptFanout<'a>(&'a dyn noko_session::ClaimedSessionStore);
impl noko_session::ClaimedSessionStore for InterruptFanout<'_> {
    fn save_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.save_claimed(a, b)
    }
    fn release_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.release_claimed(a, b)
    }
    fn transfer_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &noko_session::ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.transfer_claimed(a, b, e)
    }
    fn settle_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &noko_session::ExecutionId,
        r: bool,
    ) -> Result<(), StoreError> {
        self.0.settle_claimed(a, b, e, r)
    }
    fn publish_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &noko_session::ExecutionId,
        r: bool,
        receipt: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.0.publish_claimed(a, b, e, r, receipt)
    }
    fn prepare_empty_fanout(
        &self,
        a: &SessionSnapshot,
        e: &noko_session::ExecutionId,
        g: &str,
        j: &StepId,
        c: &Value,
        shared_workspace: bool,
    ) -> Result<(), StoreError> {
        self.0.prepare_empty_fanout(a, e, g, j, c, shared_workspace)
    }
    fn settle_fanout(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &noko_session::ExecutionId,
        _: &str,
    ) -> Result<(), StoreError> {
        Err(StoreError::Backend("interrupted after pin".into()))
    }
}

#[tokio::test]
async fn empty_fanout_reopens_and_delivers_once_without_rerunning_source() {
    use noko_store_sqlite::attempt_proof::{ClaimedStore, create_claimed};
    let h = Harness::new();
    let id = SessionId::new("empty-fanout").unwrap();
    let mut authored = serde_json::to_value(fanout_definition().authored()).unwrap();
    authored["transitions"][0]["target"]["fanoutDecl"]["writeOwnership"] =
        json!({"mode": "shared-workspace"});
    let definition =
        WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap();
    let driver = h.driver_definition(definition.clone(), json!({"items":[]}));
    let time = Utc::now();
    let initial = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: definition.authored().id.clone(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("start").unwrap()),
        created_at: time,
        updated_at: time,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let request = |resume: bool| PreflightRequest {
        definition: definition.clone(),
        payloads: &h.payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps: Some(3),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    {
        let store = h.open();
        create_claimed(
            &store,
            &initial,
            "owner",
            "fixture",
            &json!({}),
            "generation",
        )
        .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "generation").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: h.clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        assert!(
            WorkflowRunner::default()
                .run_sequential_claimed_fresh(
                    request(false),
                    &h.context(),
                    initial,
                    &runtime,
                    &store,
                    &InterruptFanout(&claim)
                )
                .await
                .is_err()
        );
        let staged = store.load(&id).unwrap();
        assert_eq!(staged.executions[0].status, ExecutionStatus::Running);
        assert!(staged.messages.is_empty());
        let workflow = DefaultValidator
            .validate_with_payloads(definition.clone(), &h.payloads, &h.context())
            .unwrap();
        let source = workflow
            .steps
            .iter()
            .find(|s| s.step.id.as_str() == "start")
            .unwrap();
        let publication = driver
            .publish_step(source, &staged, &staged.executions[0])
            .unwrap();
        assert_eq!(
            publication.fanout.unwrap().target_step_id.as_str(),
            "branch"
        );
    }
    {
        let store = h.open();
        let staged = store.load(&id).unwrap();
        let claim = ClaimedStore::bind(&store, &staged, "owner", "generation").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: h.clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let result = WorkflowRunner::default()
            .run_sequential_claimed(
                request(true),
                &h.context(),
                id.clone(),
                &runtime,
                &store,
                &claim,
            )
            .await
            .unwrap();
        assert_eq!(result.status, SessionStatus::Completed);
        assert_eq!(result.messages.len(), 1);
        assert_eq!(
            result.messages[0].payload["fanoutJoin"]["branches"],
            json!([])
        );
        assert_eq!(
            result.messages[0].payload["fanoutJoin"]["allBranchesCompleted"],
            true
        );
        assert_eq!(
            result.messages[0].payload["fanoutJoin"]["writeOwnership"],
            json!({"mode": "shared-workspace", "isolated": false})
        );
        assert_eq!(h.calls.load(Ordering::SeqCst), 1);
    }
    let reopened = h.open().load(&id).unwrap();
    assert_eq!(reopened.messages.len(), 1);
}

/// The routed fixture with its first node of `kind`, optionally review-gated.
fn start_definition(kind: &str, gated: bool) -> WorkflowDefinition {
    let mut authored = serde_json::to_value(definition(false).authored()).unwrap();
    let start = authored["nodes"]
        .as_array_mut()
        .into_iter()
        .flatten()
        .find(|node| node["id"] == "start")
        .unwrap();
    start["kind"] = json!(kind);
    if gated {
        authored["loop"] = json!({"gates":[{"id":"review","stepId":"start","required":true}]});
    }
    WorkflowDefinition::materialize(serde_json::from_value(authored).unwrap()).unwrap()
}

#[tokio::test]
async fn a_stdio_node_without_output_completes_without_a_schema_check_or_a_route() {
    let harness = Harness::new();
    let session = SessionId::new("fixture-no-output").unwrap();
    let store = harness.open();
    let complete = harness
        .run_definition(
            &store,
            &session,
            start_definition("command", false),
            false,
            noko_runner::dispatch::stdio::no_output(),
        )
        .await
        .unwrap();
    assert_eq!(complete.status, SessionStatus::Completed);
    assert_eq!(complete.executions.len(), 1);
    assert_eq!(complete.executions[0].accepted_output, Some(json!({})));
    assert!(complete.messages.is_empty());
    assert!(complete.current_step_id.is_none());
}

#[tokio::test]
async fn the_no_output_marker_cannot_bypass_a_schema_or_a_review_gate() {
    let harness = Harness::new();
    let marker = noko_runner::dispatch::stdio::no_output();
    let mut extended = marker.clone();
    extended["verdict"] = json!("confirmed");
    for (name, kind, gated, output) in [
        ("forged-agent", "agent", false, marker.clone()),
        ("gated-stdio", "command", true, marker),
        ("extended-stdio", "command", false, extended),
    ] {
        let store = harness.open();
        let session = SessionId::new(name).unwrap();
        let result = harness
            .run_definition(
                &store,
                &session,
                start_definition(kind, gated),
                false,
                output,
            )
            .await;
        assert!(
            matches!(
                &result,
                Err(SequentialRunError::Step(e)) if e.kind == FailureKind::InvalidOutput
            ),
            "{name}: {result:?}"
        );
        let saved = store.load(&session).unwrap();
        assert_eq!(saved.status, SessionStatus::Failed, "{name}");
        assert!(saved.messages.is_empty(), "{name}");
        assert!(saved.executions[0].accepted_output.is_none(), "{name}");
    }
}
