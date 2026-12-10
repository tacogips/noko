use super::*;
use noko_clock::SystemClock;
use noko_session::{
    AdapterFuture, NodeOutcome, PluginExecutionRequest, ProjectedAttachment, ProjectionError,
    SessionId, SessionStatus,
};
use noko_workflow::{
    model::{PluginId, WorkflowDefinition},
    placement::{Placement, PlacementTarget},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, PluginCatalog, ValidationContext},
};
use serde_json::json;

fn snapshot(workflow: &ValidatedWorkflow) -> SessionSnapshot {
    let now = Utc::now();
    let session_id = SessionId::new("session").unwrap();
    SessionSnapshot {
        session_id: session_id.clone(),
        root_session_id: session_id,
        parent_session_id: None,
        workflow_id: workflow.definition.authored().id.clone(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}

#[test]
fn route_requires_preflight_step_workflow_and_kind() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog::default();
    let workflow = DefaultValidator
        .validate(
            definition,
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
    let mut snapshot = snapshot(&workflow);
    let step = &workflow.steps[0];
    assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Monitored).is_ok());
    assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Projection).is_err());
    let mut changed_step = step.clone();
    changed_step.step.id = StepId::new("other").unwrap();
    assert!(
        validate_route(
            &workflow,
            &changed_step,
            &snapshot,
            &DispatchNode::Monitored
        )
        .is_err()
    );
    snapshot.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
    assert!(validate_route(&workflow, step, &snapshot, &DispatchNode::Monitored).is_err());
}

#[test]
fn timeout_admission_rejects_mismatched_route_kind() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog::default();
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let driver = DispatchDriver {
        workflow: workflow.clone(),
        nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Projection)]),
        monitored: Arc::new(PluginFixture),
        output: Arc::new(PluginFixture),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(PluginFixture),
        distributed: None,
    };
    assert!(
        crate::runner::execution::validate_timeout_routes(&workflow, None, Some(10), &driver,)
            .is_err()
    );
}

struct PluginFixture;

#[derive(Default)]
struct RouteClaim(std::sync::Mutex<Vec<String>>);
impl noko_session::ClaimedSessionStore for RouteClaim {
    fn record_route(
        &self,
        _: &SessionSnapshot,
        _: &ExecutionId,
        identity: &str,
    ) -> Result<(), noko_session::StoreError> {
        self.0.lock().unwrap().push(identity.to_owned());
        Ok(())
    }
    fn save_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
    ) -> Result<(), noko_session::StoreError> {
        unreachable!()
    }
    fn release_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
    ) -> Result<(), noko_session::StoreError> {
        unreachable!()
    }
    fn transfer_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
    ) -> Result<(), noko_session::StoreError> {
        unreachable!()
    }
    fn settle_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
        _: bool,
    ) -> Result<(), noko_session::StoreError> {
        unreachable!()
    }
    fn publish_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
        _: bool,
        _: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), noko_session::StoreError> {
        unreachable!()
    }
}

#[tokio::test]
async fn external_projection_claim_records_only_validated_route() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"projection"}]}))
            .unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog::default();
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let driver = DispatchDriver {
        workflow: workflow.clone(),
        nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Projection)]),
        monitored: Arc::new(PluginFixture),
        output: Arc::new(PluginFixture),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(PluginFixture),
        distributed: None,
    };
    let mut child = snapshot(&workflow);
    child.metadata = json!({"externalPinChain": [{}]});
    let claim = RouteClaim::default();
    let execution = ExecutionId::new("exec").unwrap();
    let step = &workflow.steps[0];
    let _ = driver
        .execute_claimed_owned(
            step,
            &child,
            &execution,
            CancellationToken::new(),
            None,
            Some(&claim),
        )
        .await;
    assert_eq!(*claim.0.lock().unwrap(), ["noko:projection:v1"]);
    child.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
    assert!(
        driver
            .execute_claimed_owned(
                step,
                &child,
                &execution,
                CancellationToken::new(),
                None,
                Some(&claim)
            )
            .await
            .is_err()
    );
    assert_eq!(claim.0.lock().unwrap().len(), 1);
}

struct TimeoutFixture(bool);
impl PluginExecutor for TimeoutFixture {
    fn supports_step_timeout(
        &self,
        _: &noko_workflow::model::WorkflowId,
        _: &AuthorizedPluginTarget,
    ) -> bool {
        true
    }
    fn step_teardown_verified(
        &self,
        _: &noko_workflow::model::WorkflowId,
        _: &AuthorizedPluginTarget,
    ) -> bool {
        self.0
    }
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(noko_session::AdapterError("synthetic failure".into())) })
    }
}

#[test]
fn timeout_capability_requires_exact_command_result_route_and_host() {
    for id in ["noko/command-result", "fixture"] {
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({
                "id":"demo", "steps":[{"id":"step", "nodeId":"n"}],
                "nodes":[{"id":"n", "kind":"plugin", "pluginId":id}]
            }))
            .unwrap(),
        )
        .unwrap();
        let catalog = PluginCatalog {
            allowed: [PluginId::new(id).unwrap()].into(),
        };
        let workflow = Arc::new(
            DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    },
                )
                .unwrap(),
        );
        let mut driver = DispatchDriver {
            workflow: workflow.clone(),
            nodes: BTreeMap::from([(
                NodeId::new("n").unwrap(),
                DispatchNode::Plugin {
                    input: Value::Null,
                    attachments: vec![],
                },
            )]),
            monitored: Arc::new(PluginFixture),
            output: Arc::new(PluginFixture),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: Some(Arc::new(TimeoutFixture(true))),
            projector: Arc::new(PluginFixture),
            distributed: None,
        };
        let step = &workflow.steps[0];
        assert_eq!(
            driver.supports_workflow_step_timeout(&workflow, step),
            id == "noko/command-result"
        );
        driver.plugin_executor = None;
        assert!(!driver.supports_workflow_step_timeout(&workflow, step));
    }
}

#[tokio::test]
async fn command_timeout_route_preserves_teardown_evidence() {
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id":"demo", "steps":[{"id":"step", "nodeId":"n"}],
            "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/command-result"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog {
        allowed: [PluginId::new("noko/command-result").unwrap()].into(),
    };
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let snapshot = snapshot(&workflow);
    for verified in [false, true] {
        let driver = DispatchDriver {
            workflow: workflow.clone(),
            nodes: BTreeMap::from([(
                NodeId::new("n").unwrap(),
                DispatchNode::Plugin {
                    input: Value::Null,
                    attachments: vec![],
                },
            )]),
            monitored: Arc::new(PluginFixture),
            output: Arc::new(PluginFixture),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: Some(Arc::new(TimeoutFixture(verified))),
            projector: Arc::new(PluginFixture),
            distributed: None,
        };
        let cancel = CancellationToken::new();
        cancel.cancel();
        let error = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("attempt").unwrap(),
                cancel,
            )
            .await
            .err()
            .unwrap();
        assert_eq!(
            error.teardown,
            Some(if verified {
                crate::attempt::TeardownResult::Verified
            } else {
                crate::attempt::TeardownResult::Unverified
            })
        );
        if verified {
            assert_eq!(error.kind, FailureKind::Cancelled);
        }
    }
}

impl PluginExecutor for PluginFixture {
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let mut outcome = self.execute_authored(target, request, authored).await?;
            outcome.output["workflow"] = json!(workflow_id.as_str());
            Ok(outcome)
        })
    }

    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        assert!(
            matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "fixture")
        );
        Box::pin(async move {
            Ok(NodeOutcome {
                output: json!({"authored": authored.config, "version": authored.version, "runtime": request.input}),
            })
        })
    }
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        unreachable!("dispatch must use the configured hook")
    }

    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a serde_json::Map<String, Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        assert!(
            matches!(target, AuthorizedPluginTarget::BuiltIn { canonical_id } if canonical_id.as_str() == "fixture")
        );
        Box::pin(async move {
            Ok(NodeOutcome {
                output: json!({"authored": configuration, "runtime": request.input}),
            })
        })
    }
}

impl AttachmentProjector for PluginFixture {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!("the fixture has no attachments")
    }
}

impl MonitoredOutput for PluginFixture {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }

    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!("the fixture only stages output")
    }
}

impl StepExecutionDriver for PluginFixture {
    fn max_fanout_concurrency(&self) -> usize {
        3
    }
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!("the plugin route is not monitored")
    }

    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!("the fixture only stages output")
    }
}

#[tokio::test]
async fn dispatch_forwards_only_the_preflight_plugin_configuration() {
    let authored = json!({"enabled": true, "nested": ["fixture", {"count": 4}]});
    let runtime = json!({"config": {"enabled": false}, "value": "input"});
    let catalog = PluginCatalog {
        allowed: [PluginId::new("fixture").unwrap()].into(),
    };
    for (node, expected, version) in [
        (
            json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "config":authored}]}),
            authored.clone(),
            None,
        ),
        (
            json!({"nodes":[{"id":"n", "kind":"addon", "addonId":"fixture", "config":authored}]}),
            authored.clone(),
            None,
        ),
        (
            json!({"nodeRegistry":[{"id":"n", "kind":"task", "addon":{"name":"fixture", "config":authored}}]}),
            authored.clone(),
            None,
        ),
        (
            json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture"}]}),
            Value::Null,
            None,
        ),
        (
            json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "version":"2"}]}),
            Value::Null,
            Some("2"),
        ),
        (
            json!({"nodes":[{"id":"n", "kind":"plugin", "pluginId":"fixture", "version":"1", "config":authored}]}),
            authored.clone(),
            Some("1"),
        ),
    ] {
        let mut source = json!({"id":"demo", "steps":[{"id":"step", "nodeId":"n"}]});
        source
            .as_object_mut()
            .unwrap()
            .extend(node.as_object().unwrap().clone());
        let definition =
            WorkflowDefinition::materialize(serde_json::from_value(source).unwrap()).unwrap();
        let workflow = Arc::new(
            DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    },
                )
                .unwrap(),
        );
        let snapshot = snapshot(&workflow);
        let driver = DispatchDriver {
            workflow,
            nodes: BTreeMap::from([(
                NodeId::new("n").unwrap(),
                DispatchNode::Plugin {
                    input: runtime.clone(),
                    attachments: vec![],
                },
            )]),
            monitored: Arc::new(PluginFixture),
            output: Arc::new(PluginFixture),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: Some(Arc::new(PluginFixture)),
            projector: Arc::new(PluginFixture),
            distributed: None,
        };
        let output = driver
            .execute_and_validate(
                &driver.workflow.steps[0],
                &snapshot,
                &ExecutionId::new("attempt").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(
            output.accepted_output,
            json!({"authored": expected, "version": version, "runtime": runtime, "workflow": "demo"})
        );
        let mut wrong_snapshot = snapshot.clone();
        wrong_snapshot.workflow_id = noko_workflow::model::WorkflowId::new("other").unwrap();
        assert!(
            driver
                .execute_and_validate(
                    &driver.workflow.steps[0],
                    &wrong_snapshot,
                    &ExecutionId::new("attempt").unwrap(),
                    CancellationToken::new(),
                )
                .await
                .is_err()
        );
    }
}

#[test]
fn placed_kind_must_exactly_match_preflight() {
    let agent = NodeKind::Agent(Default::default());
    let mut request = NodeRequest {
        execution_key: String::new(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: vec![],
        },
        node_kind: agent.clone(),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: Value::Null,
        exports: vec![],
    };
    let placed = |request| DispatchNode::Placed {
        request: Box::new(request),
        deadline: None,
    };
    assert!(route_matches(&agent, &placed(request.clone())));
    request.node_kind = NodeKind::Sleep(Default::default());
    assert!(!route_matches(&agent, &placed(request)));
    let different_agent =
        serde_json::from_value(json!({"kind":"agent", "prompt":"changed"})).unwrap();
    let request = placed(NodeRequest {
        execution_key: String::new(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: vec![],
        },
        node_kind: different_agent,
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: Value::Null,
        exports: vec![],
    });
    assert!(!route_matches(&agent, &request));
}

#[test]
fn nested_dispatch_wrappers_forward_external_resolver() {
    use crate::runner::fanout::external::{
        CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
        WithExternalCallees,
    };
    struct Resolver(PluginCatalog);
    impl ExternalCalleeResolver for Resolver {
        fn resolve(
            &self,
            _: &CalleeRequest<'_>,
        ) -> Result<CalleeDefinition, CalleeResolutionError> {
            Err(CalleeResolutionError::Unknown)
        }
        fn validation_context(&self) -> ValidationContext<'_> {
            ValidationContext {
                catalog: &self.0,
                actions: &[],
            }
        }
        fn driver(
            &self,
            _: &crate::preflight::ValidatedRun,
            _: &noko_workflow::validate::NodePayloads,
        ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
            Err(CalleeResolutionError::Unknown)
        }
    }
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog::default();
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let make = |monitored: Arc<dyn StepExecutionDriver>| DispatchDriver {
        workflow: workflow.clone(),
        nodes: BTreeMap::new(),
        monitored,
        output: Arc::new(PluginFixture),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: None,
        projector: Arc::new(PluginFixture),
        distributed: None,
    };
    let resolver = Arc::new(Resolver(PluginCatalog::default()));
    let inner = WithExternalCallees {
        inner: PluginFixture,
        resolver,
    };
    let outer = make(Arc::new(make(Arc::new(inner))));
    assert!(outer.external_callees().is_some());
    assert_eq!(outer.max_fanout_concurrency(), 3);
}

struct WorkerDispatchFixture(std::sync::atomic::AtomicUsize);
impl StepExecutionDriver for WorkerDispatchFixture {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Box::pin(async {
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
        unreachable!()
    }
}

#[tokio::test]
async fn worker_model_policy_is_enforced_before_agent_dispatch() {
    for (role, model, base_url, expected) in [
        (Some("worker"), Some("model-a"), false, None),
        (Some("manager"), Some("model-b"), false, None),
        (None, Some("model-b"), false, None),
        (
            Some("worker"),
            Some(""),
            true,
            Some("process.requiredWorkerModel: step worker model custom, required model-a"),
        ),
        (
            Some("worker"),
            Some("model-b"),
            false,
            Some("process.requiredWorkerModel: step worker model model-b, required model-a"),
        ),
        (
            Some("worker"),
            None,
            false,
            Some("process.requiredWorkerModel: step worker model <empty>, required model-a"),
        ),
    ] {
        let node = json!({"id":"n", "kind":"agent"});
        let mut payload = json!({"nodeType":"agent"});
        if let Some(model) = model {
            payload["model"] = json!(model);
        }
        if base_url {
            payload["baseURL"] = json!("https://example.invalid");
        }
        let payloads =
            noko_workflow::validate::NodePayloads::from([(NodeId::new("n").unwrap(), payload)]);
        let mut step = json!({"id":"worker", "nodeId":"n"});
        if let Some(role) = role {
            step["role"] = json!(role);
        }
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({
                "id":"demo", "nodes":[node], "steps":[step],
                "loop":{"policies":{"process":{"requiredWorkerModel":"model-a"}}}
            }))
            .unwrap(),
        )
        .unwrap();
        let catalog = PluginCatalog::default();
        let workflow = Arc::new(
            DefaultValidator
                .validate_with_payloads(
                    definition,
                    &payloads,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    },
                )
                .unwrap(),
        );
        let fixture = Arc::new(WorkerDispatchFixture(std::sync::atomic::AtomicUsize::new(
            0,
        )));
        let driver = DispatchDriver {
            workflow: workflow.clone(),
            nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Monitored)]),
            monitored: fixture.clone(),
            output: Arc::new(PluginFixture),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(PluginFixture),
            distributed: None,
        };
        let result = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot(&workflow),
                &ExecutionId::new("exec").unwrap(),
                CancellationToken::new(),
            )
            .await;
        assert_eq!(
            fixture.0.load(std::sync::atomic::Ordering::SeqCst),
            usize::from(expected.is_none())
        );
        match expected {
            None => assert!(result.is_ok()),
            Some(message) => {
                let error = result.err().expect("worker model must be denied");
                assert_eq!(error.kind, FailureKind::PolicyBlocked);
                assert_eq!(error.message, message);
            }
        }
    }
}

#[tokio::test]
async fn worker_model_uses_validated_agent_payload_for_registry_and_inline_nodes() {
    // `shape` is the resolved payload form: explicit nodeType, a legacy
    // backend pin without nodeType, or a backend policy supplying the model.
    for (registry, shape, model, accepted) in [
        (true, "typed", "model-a", true),
        (true, "typed", "model-b", false),
        (false, "typed", "model-a", true),
        (false, "typed", "model-b", false),
        (true, "legacy", "model-a", true),
        (true, "legacy", "model-b", false),
        (true, "policy", "model-a", true),
        (true, "policy", "model-b", false),
    ] {
        let node = if registry {
            json!({"id":"n", "kind":"task"})
        } else {
            json!({"id":"n", "kind":"agent"})
        };
        let mut source = json!({"id":"demo", "steps":[{"id":"worker", "nodeId":"n", "role":"worker"}],
            "loop":{"policies":{"process":{"requiredWorkerModel":"model-a"}}}});
        source[if registry { "nodeRegistry" } else { "nodes" }] = json!([node]);
        let definition =
            WorkflowDefinition::materialize(serde_json::from_value(source).unwrap()).unwrap();
        let payloads = noko_workflow::validate::NodePayloads::from([(
            NodeId::new("n").unwrap(),
            match shape {
                "typed" => json!({"nodeType":"agent", "model":model}),
                "legacy" => json!({"executionBackend":"codex-agent", "model":model}),
                _ => json!({"backendPolicy":{"allowed":["codex-agent"], "preferred":[],
                    "modelByBackend":["codex-agent", model]}}),
            },
        )]);
        let catalog = PluginCatalog::default();
        let workflow = Arc::new(
            DefaultValidator
                .validate_with_payloads(
                    definition,
                    &payloads,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[],
                    },
                )
                .unwrap(),
        );
        let fixture = Arc::new(WorkerDispatchFixture(Default::default()));
        let driver = DispatchDriver {
            workflow: workflow.clone(),
            nodes: BTreeMap::from([(NodeId::new("n").unwrap(), DispatchNode::Monitored)]),
            monitored: fixture.clone(),
            output: Arc::new(PluginFixture),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(PluginFixture),
            distributed: None,
        };
        let result = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot(&workflow),
                &ExecutionId::new("exec").unwrap(),
                CancellationToken::new(),
            )
            .await;
        assert_eq!(
            fixture.0.load(std::sync::atomic::Ordering::SeqCst),
            usize::from(accepted),
            "{shape} {model}"
        );
        if accepted {
            assert!(result.is_ok());
        } else {
            let error = result.err().expect("worker model must be denied");
            assert_eq!(error.kind, FailureKind::PolicyBlocked);
            assert_eq!(
                error.message,
                "process.requiredWorkerModel: step worker model model-b, required model-a"
            );
        }
    }
}

mod stall_policy_test;
