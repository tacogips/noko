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
        execution::{SequentialRun, SequentialRunError, StagedStepOutput},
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

    fn driver(&self, changed: bool, output: Value) -> DispatchDriver {
        let node = NodeId::new("start").unwrap();
        let workflow = DefaultValidator
            .validate_with_payloads(definition(changed), &self.payloads, &self.context())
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
        .with_local_routes(&self.payloads)
        .unwrap()
    }

    async fn run(
        &self,
        store: &dyn SessionStore,
        session: &SessionId,
        changed: bool,
        resume: bool,
        output: Value,
    ) -> Result<SessionSnapshot, SequentialRunError> {
        let driver = self.driver(changed, output);
        WorkflowRunner::default()
            .run_sequential(
                PreflightRequest {
                    definition: definition(changed),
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
