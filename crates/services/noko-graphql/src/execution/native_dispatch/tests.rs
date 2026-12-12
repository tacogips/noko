use super::*;
use noko_clock::SystemClock;
use noko_session::{Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError};
use noko_workflow::model::WorkflowDefinition;
use serde_json::json;

#[path = "tests/predicates.rs"]
mod predicates;

impl noko_runner::dispatch::MonitoredStdioExecutor for Unused {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a noko_session::NodePayload,
        _: &'a noko_runner::dispatch::AttemptExecutionContext,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        unreachable!()
    }
}

fn workflow(source: Value) -> ValidatedWorkflow {
    ValidatedWorkflow {
        definition: WorkflowDefinition::materialize(serde_json::from_value(source).unwrap())
            .unwrap(),
        steps: vec![],
        dynamic_child_step_budget: None,
    }
}

#[test]
fn native_host_default_rejects_unqualified_lookup() {
    struct Host;
    impl NativeHost for Host {
        fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
            panic!("legacy lookup was not explicitly enabled")
        }
        #[cfg(target_os = "linux")]
        fn linux_broker(
            &self,
            _: &NodeId,
        ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
            panic!("legacy broker lookup was not explicitly enabled")
        }
        #[cfg(target_os = "macos")]
        fn apple_admission(
            &self,
            _: &NodeId,
        ) -> Result<Option<Arc<noko_sandbox::AppleContainerAdmission>>, ExecutionRejection>
        {
            panic!("legacy admission lookup was not explicitly enabled")
        }
    }
    assert!(
        Host.inputs_for_workflow(
            &WorkflowId::new("workflow").unwrap(),
            &NodeId::new("node").unwrap(),
        )
        .is_err()
    );
    #[cfg(target_os = "linux")]
    assert!(
        Host.linux_broker_for_workflow(
            &WorkflowId::new("workflow").unwrap(),
            &NodeId::new("node").unwrap()
        )
        .unwrap()
        .is_none()
    );
    #[cfg(target_os = "macos")]
    assert!(
        Host.apple_admission_for_workflow(
            &WorkflowId::new("workflow").unwrap(),
            &NodeId::new("node").unwrap()
        )
        .unwrap()
        .is_none()
    );
}

#[test]
fn native_bind_passes_each_executing_workflow_to_host() {
    struct WorkflowHost;
    impl NativeHost for WorkflowHost {
        fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
            panic!("unqualified lookup must not be used")
        }
        fn inputs_for_workflow(
            &self,
            workflow: &WorkflowId,
            _: &NodeId,
        ) -> Result<NativeInputs, ExecutionRejection> {
            Err(ExecutionRejection {
                code: "FIXTURE".into(),
                message: workflow.to_string(),
            })
        }
    }
    let id = NodeId::new("n").unwrap();
    let payload = json!({"nodeType":"container"});
    let payloads = NodePayloads::from([(id.clone(), payload.clone())]);
    let factory = NativeDispatchFactory::new(Arc::new(Unused), Arc::new(WorkflowHost));
    for name in ["first", "second"] {
        let flow = workflow(json!({"id":name,"nodes":[{"id":"n","kind":"container"}]}));
        let monitored = MonitoredDriver {
            nodes: [(
                id.clone(),
                noko_runner::runner::dispatch::MonitoredConfig {
                    kind: MonitoredKind::Stdio {
                        executor: Arc::new(Unused),
                        policies: Default::default(),
                        policy_input: Default::default(),
                    },
                    payload: noko_session::NodePayload {
                        input: payload.clone(),
                        tool_policy: noko_session::ToolPolicy {
                            preset: noko_session::ToolPolicyPreset::Default,
                        },
                    },
                    stall: noko_workflow::model::policy::resolve_stall_recovery(
                        None, None, None, None,
                    ),
                    deadline: None,
                    teardown_timeout: std::time::Duration::from_secs(1),
                },
            )]
            .into(),
            clock: Arc::new(SystemClock),
            receipt: Arc::new(Unused),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(Unused),
        };
        let error = factory
            .bind(std::slice::from_ref(&id), &flow, &payloads, monitored)
            .err()
            .unwrap();
        assert_eq!(error.message, name);
    }
}

#[test]
fn selects_only_direct_container_routes_and_requires_their_effective_payloads() {
    let workflow = workflow(json!({"id":"test","nodes":[
        {"id":"c", "kind":"container"},
        {"id":"cmd", "kind":"command"},
        {"id":"other", "kind":"projection"}
    ]}));
    let c = NodeId::new("c").unwrap();
    let cmd = NodeId::new("cmd").unwrap();
    let mut payloads = NodePayloads::new();
    assert!(native_nodes(&workflow, &payloads).is_err());
    payloads.insert(c.clone(), json!({"nodeType":"container"}));
    assert_eq!(native_nodes(&workflow, &payloads).unwrap(), vec![c.clone()]);
    payloads.insert(
        cmd.clone(),
        json!({"nodeType":"command", "sandbox":{"backend":"container"}}),
    );
    assert_eq!(
        native_nodes(&workflow, &payloads).unwrap(),
        vec![c.clone(), cmd.clone()]
    );
    payloads.insert(cmd, json!({"nodeType":"command"}));
    assert_eq!(native_nodes(&workflow, &payloads).unwrap(), vec![c]);
}

#[test]
fn registry_selects_only_resolved_container_payloads() {
    let workflow = workflow(json!({
        "id":"test",
        "nodeRegistry":[
            {"id":"registry", "kind":"task", "nodeFile":"nodes/registry.json"},
            {"id":"optional", "kind":"task", "nodeFile":"nodes/optional.json"}
        ],
        "steps":[{"id":"run", "nodeId":"registry"}]
    }));
    let id = NodeId::new("registry").unwrap();
    let payloads = NodePayloads::from([(id.clone(), json!({"nodeType":"container"}))]);
    assert_eq!(
        native_nodes(&workflow, &payloads).unwrap(),
        vec![id.clone()]
    );
    // D-P11-BUNDLE-CMD: a command payload is selected only when its sandbox
    // backend is container. Host command payloads stay refused (P7-11).
    let command = json!({"nodeType":"command", "sandbox":{"backend":"container"}});
    let payloads = NodePayloads::from([(id.clone(), command)]);
    assert_eq!(
        native_nodes(&workflow, &payloads).unwrap(),
        vec![id.clone()]
    );
    let host = NodePayloads::from([(id.clone(), json!({"nodeType":"command"}))]);
    assert!(native_nodes(&workflow, &host).unwrap().is_empty());
    for payload in [
        json!({"nodeType":"command", "sandbox":{"container":{}}}),
        json!({"nodeType":"agent", "sandbox":{"backend":"container"}}),
    ] {
        let payloads = NodePayloads::from([(id.clone(), payload)]);
        assert!(native_nodes(&workflow, &payloads).is_err());
    }
    let payloads = NodePayloads::from([(id, json!({"nodeType":"agent"}))]);
    assert!(native_nodes(&workflow, &payloads).unwrap().is_empty());
}

#[test]
fn direct_agent_container_sandbox_fails_before_base_dispatch() {
    let factory = NativeDispatchFactory::new(Arc::new(Unused), Arc::new(Unused));
    let workflow = workflow(json!({"id":"test","nodes":[{"id":"agent","kind":"agent"}]}));
    let payloads = NodePayloads::from([(
        NodeId::new("agent").unwrap(),
        json!({"nodeType":"agent", "sandbox":{"backend":"container"}}),
    )]);
    assert!(factory.driver(&workflow, &payloads).is_err());
    assert!(factory.monitored_driver(&workflow, &payloads).is_err());

    let authored = self::workflow(json!({"id":"test","nodes":[
        {"id":"agent","kind":"agent","sandbox":{"backend":"container"}}
    ]}));
    assert!(factory.driver(&authored, &NodePayloads::new()).is_err());
}

#[test]
fn base_driver_is_untouched_for_ordinary_nodes_and_explicit_conflicts_fail() {
    let base = Arc::new(BaseFactory(Arc::new(Unused)));
    let factory = NativeDispatchFactory::new(base.clone(), Arc::new(Unused));
    let ordinary = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"projection"}]}));
    let accepted = factory.driver(&ordinary, &NodePayloads::new()).unwrap();
    assert!(Arc::ptr_eq(&accepted.monitored, &base.0));

    let container = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"container"}]}));
    let payloads =
        NodePayloads::from([(NodeId::new("n").unwrap(), json!({"nodeType":"container"}))]);
    let error = factory.driver(&container, &payloads).err().unwrap();
    assert_eq!(error.code, "INVALID_EXECUTION");
}

struct Unused;

impl noko_runner::dispatch::BackendEventReceipt for Unused {
    fn persist<'a>(
        &'a self,
        _: &'a noko_runner::dispatch::ObservedBackendEvent,
    ) -> noko_session::AdapterFuture<'a, ()> {
        unreachable!()
    }
}

impl noko_runner::runner::fanout::external::ExternalCalleeResolver for Unused {
    fn resolve(
        &self,
        _: &noko_runner::runner::fanout::external::CalleeRequest<'_>,
    ) -> Result<
        noko_runner::runner::fanout::external::CalleeDefinition,
        noko_runner::runner::fanout::external::CalleeResolutionError,
    > {
        unreachable!()
    }
    fn validation_context(&self) -> noko_workflow::validate::ValidationContext<'_> {
        unreachable!()
    }
    fn driver(
        &self,
        _: &noko_runner::preflight::ValidatedRun,
        _: &NodePayloads,
    ) -> Result<
        Arc<dyn StepExecutionDriver>,
        noko_runner::runner::fanout::external::CalleeResolutionError,
    > {
        unreachable!()
    }
}

#[test]
fn max_concurrency_caps_fanout_wave() {
    use std::os::unix::fs::PermissionsExt;
    let leaf = || MonitoredDriver {
        nodes: Default::default(),
        clock: Arc::new(SystemClock),
        receipt: Arc::new(Unused),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Unused),
    };
    static BASE: std::sync::OnceLock<
        noko_runner::runner::fanout::external::WithExternalCallees<MonitoredDriver>,
    > = std::sync::OnceLock::new();
    let base = BASE.get_or_init(
        || noko_runner::runner::fanout::external::WithExternalCallees {
            inner: leaf(),
            resolver: Arc::new(Unused),
        },
    );
    assert!(base.external_callees().is_some());
    let routes = NativeMonitoredRoutes {
        nodes: Default::default(),
        base: Arc::new(super::super::launch::launch_overrides::CappedDriver {
            inner: base,
            cap: 4,
        }),
        native: leaf(),
    };
    let workflow = workflow(json!({"id":"test","nodes":[{"id":"n","kind":"projection"}]}));
    let dispatch = BaseFactory(Arc::new(routes))
        .driver(&workflow, &NodePayloads::new())
        .unwrap();
    let root = std::env::temp_dir().join(format!("noko-wrapper-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root.canonicalize().unwrap()).unwrap(),
    );
    let witness = super::super::route_witness::WitnessDriver {
        driver: &dispatch,
        external_callees: None,
        registration: None,
        factory: &Unused,
        store: &store,
        owner: "test",
        gather: None,
        fanout_cap: None,
        limits: Default::default(),
    };
    assert!(witness.external_callees().is_some());
    assert_eq!(witness.max_fanout_concurrency(), 4);
    let capped_witness = super::super::route_witness::WitnessDriver {
        fanout_cap: Some(1),
        ..witness
    };
    assert_eq!(capped_witness.max_fanout_concurrency(), 1);
    let capped = super::super::launch::launch_overrides::CappedDriver {
        inner: &dispatch,
        cap: 1,
    };
    assert!(capped.external_callees().is_some());
    assert_eq!(capped.max_fanout_concurrency(), 1);
    let uncapped = super::super::launch::launch_overrides::CappedDriver {
        inner: &dispatch,
        cap: usize::MAX,
    };
    assert_eq!(uncapped.max_fanout_concurrency(), 4);
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

impl NativeHost for Unused {
    fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        unreachable!("no native node may be bound")
    }
}

impl ExecutionFactory for Unused {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        unreachable!("test uses a prevalidated workflow")
    }

    fn driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        unreachable!("unsupported node must not reach the base factory")
    }

    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        unreachable!("unsupported node must not reach the base factory")
    }
}

struct BaseFactory(Arc<dyn StepExecutionDriver>);

impl ExecutionFactory for BaseFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        unreachable!("test uses a prevalidated workflow")
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: [(NodeId::new("n").unwrap(), DispatchNode::Projection)].into(),
            monitored: self.0.clone(),
            clock: Arc::new(SystemClock),
            output: Arc::new(Unused),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Unused),
            distributed: None,
        })
    }

    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        unreachable!("the ordinary and explicit conflicting routes must not be replaced")
    }
}

impl AttachmentProjector for Unused {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}

impl MonitoredOutput for Unused {
    fn validate_and_stage(&self, _: &ValidatedStep, _: Value) -> Result<StagedStepOutput, String> {
        unreachable!()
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

impl StepExecutionDriver for Unused {
    fn external_callees(
        &self,
    ) -> Option<&dyn noko_runner::runner::fanout::external::ExternalCalleeResolver> {
        Some(self)
    }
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
        unreachable!()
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
