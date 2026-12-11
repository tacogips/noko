#![cfg(unix)]
use noko_adapter::workflow_plugin::{
    WorkflowBinding, WorkflowCommand,
    composition::OwnedBuiltinHost,
    data::{DataConfig, DataConfigProvider},
    owned::OwnedWorkflowPluginAdapter,
};
use noko_clock::SystemClock;
use noko_graphql::{
    Scope,
    execution::{
        BuiltinDispatchFactory, BuiltinDispatchHost, ExecuteWorkflowInput, ExecutionFactory,
        ExecutionPrincipal, ExecutionProvider, ExecutionRejection, SqliteExecutionProvider,
        TrustedWorkflow,
    },
};
use noko_memory::store::records::RecordQueryLimits;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::{GuardedFetch, UnavailableBridge},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::MonitoredOutput,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    PluginAction, PluginAuthoredContext, PluginError, PluginEventSink, PluginExecutionEvent,
    PluginExecutionRequest, PluginExecutor, PluginResolver, ProjectedAttachment, ProjectionError,
    SessionId, SessionSnapshot, SessionStore, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{PluginId, StepId, WorkflowDefinition},
    plugin::{AuthorizedPluginTarget, ResolvedPluginAction},
    validate::{
        DefaultValidator, NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow,
        ValidationContext,
    },
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    pin::Pin,
    sync::Arc,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Ports;
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
impl AttachmentProjector for Ports {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Ports {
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
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(match step.step.id.as_str() {
            "data" => Some(StepId::new("set").unwrap()),
            "set" => Some(StepId::new("get").unwrap()),
            "external" => Some(StepId::new("mixed-data").unwrap()),
            _ => None,
        })
    }
}
impl StepExecutionDriver for Ports {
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
struct Config;
impl DataConfigProvider for Config {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        Ok(DataConfig {
            version: None,
            config: json!({"payload":{"trusted":true}})
                .as_object()
                .unwrap()
                .clone(),
        })
    }
}
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async { panic!("unexpected network") })
    }
}
struct Host {
    root: std::path::PathBuf,
    #[allow(dead_code)] // Shared fixture retains the execution store.
    store: Arc<SqliteStore>,
}
impl BuiltinDispatchHost for Host {
    fn bind(
        &self,
        workflow: &ValidatedWorkflow,
    ) -> Result<OwnedWorkflowPluginAdapter, ExecutionRejection> {
        let id = workflow.definition.authored().id.clone();
        let builtin = OwnedBuiltinHost {
            workflow_id: id.clone(),
            data_config: Arc::new(Config),
            owner_root: noko_adapter::workflow_plugin::composition::OwnerRoot::new(
                &self.root,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            kv_store_id: "state".into(),
            kv_scopes: BTreeSet::new(),
            cache_scopes: BTreeSet::new(),
            maintenance_cache_ids: BTreeSet::new(),
            allowed_memories: BTreeSet::new(),
            persona_memory: None,
            memory_query_limits: RecordQueryLimits::default(),
            default_node_id: None,
            intent_root: self.root.clone(),
            intent_store_id: "intent".into(),
            intent_scope: "workflow".into(),
            clock: Arc::new(SystemClock),
            fetcher: NoNetwork,
            browser: UnavailableBridge,
            discovery_providers: vec![],
            discovery_credentials: None,
            web_timeout_ceiling: Duration::from_secs(1),
        };
        Ok(OwnedWorkflowPluginAdapter {
            workflow_id: id,
            stores: vec![],
            admission: PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                .unwrap(),
            registry: PluginInvocationRegistry::new(),
            host: PluginLaunchHost {
                app_root: self.root.clone(),
                owner_home: self.root.clone(),
                worker_executable: self.root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            },
            bindings: Vec::<WorkflowBinding>::new(),
            commands: Arc::new(Ports),
            builtins: Arc::new(builtin),
            git_commit: None,
            git_transport: None,
            caller_ceiling: ScopeSet::default(),
            timeout: Duration::from_secs(1),
        })
    }
}
struct Base;
impl ExecutionFactory for Base {
    fn resolve(&self, name: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name == "chain" {
            let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
                "id":"flow", "nodes":[
                    {"id":"data","kind":"plugin","pluginId":"noko/json-compose"},
                    {"id":"set","kind":"plugin","pluginId":"noko/kv-set"},
                    {"id":"get","kind":"plugin","pluginId":"noko/kv-get"}
                ], "steps":[{"id":"data","nodeId":"data"},{"id":"set","nodeId":"set"},{"id":"get","nodeId":"get"}],
                "transitions":[{"fromStepId":"data","target":{"kind":"local","toStepId":"set"}},{"fromStepId":"set","target":{"kind":"local","toStepId":"get"}}]
            })).unwrap()).unwrap();
            return Ok(TrustedWorkflow {
                name: name.into(),
                definition,
                payloads: NodePayloads::new(),
                catalog: PluginCatalog {
                    allowed: ["noko/json-compose", "noko/kv-set", "noko/kv-get"]
                        .into_iter()
                        .map(|id| PluginId::new(id).unwrap())
                        .collect(),
                },
                actions: vec![],
                max_loop_iterations: 0,
            });
        }
        let action = match name {
            "data" => "noko/json-compose",
            "set" => "noko/kv-set",
            "get" | "other-get" | "forbidden-get" => "noko/kv-get",
            "scope" => "noko/kv-get",
            "unavailable" => "noko/git-push",
            _ => unreachable!(),
        };
        let flow_id = match name {
            "other-get" => "other-flow",
            "forbidden-get" => "forbidden",
            _ => "flow",
        };
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":flow_id,"nodes":[{"id":name,"kind":"plugin","pluginId":action}],"steps":[{"id":"step","nodeId":name}]})).unwrap()).unwrap();
        let payloads = NodePayloads::new();
        Ok(TrustedWorkflow {
            name: name.into(),
            definition,
            payloads,
            catalog: PluginCatalog {
                allowed: [PluginId::new(action).unwrap()].into(),
            },
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let nodes = workflow
            .steps
            .iter()
            .map(|step| {
                let id = step.step.node_id.clone();
                let input = match id.as_str() {
                    "set" => json!({"key":"k","value":42}),
                    "get" | "other-get" | "forbidden-get" => json!({"key":"k"}),
                    "scope" => json!({"scope":"forbidden","key":"k"}),
                    _ => json!({}),
                };
                (
                    id,
                    DispatchNode::Plugin {
                        input,
                        attachments: vec![],
                    },
                )
            })
            .collect();
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes,
            monitored: Arc::new(Ports),
            output: Arc::new(Ports),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Ports),
            distributed: None,
        })
    }
}
fn input(name: &str) -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
        workflow_name: name.into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: Some(3),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    }
}
#[tokio::test]
async fn service_executes_owned_builtin_host() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-builtin-factory-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let host = Arc::new(Host {
        root: root.clone(),
        store: store.clone(),
    });
    let factory = Arc::new(BuiltinDispatchFactory::new(Arc::new(Base), host));
    let provider = SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock));
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    let chain = provider
        .execute_workflow(&principal, input("chain"))
        .await
        .unwrap();
    let chain_snapshot = store
        .load(&SessionId::new(&chain.session_id).unwrap())
        .unwrap();
    assert_eq!(chain_snapshot.executions.len(), 3);
    assert_eq!(
        chain_snapshot.executions[0]
            .accepted_output
            .as_ref()
            .unwrap(),
        &json!({"trusted":true})
    );
    assert_eq!(
        chain_snapshot.executions[2]
            .accepted_output
            .as_ref()
            .unwrap()["value"],
        42
    );
    for name in ["data", "set", "get"] {
        let result = provider
            .execute_workflow(&principal, input(name))
            .await
            .unwrap();
        assert_eq!(result.exit_code, 0, "{name}");
        let snapshot = store
            .load(&SessionId::new(&result.session_id).unwrap())
            .unwrap();
        let value = snapshot.executions[0].accepted_output.as_ref().unwrap();
        if name == "data" {
            assert_eq!(value, &json!({"trusted":true}));
        }
        if name == "get" {
            assert_eq!(value["value"], 42);
        }
    }
    let other = provider
        .execute_workflow(&principal, input("other-get"))
        .await
        .unwrap();
    let other_snapshot = store
        .load(&SessionId::new(&other.session_id).unwrap())
        .unwrap();
    let other_output = other_snapshot.executions[0]
        .accepted_output
        .as_ref()
        .unwrap();
    assert_eq!(other_output["found"], false);
    assert_eq!(other_output["value"], Value::Null);
    for name in ["scope", "unavailable"] {
        let error = provider
            .execute_workflow(&principal, input(name))
            .await
            .err()
            .expect("execution must be rejected");
        assert_eq!(error.code, "EXECUTION_FAILED", "{name}");
        assert_eq!(error.message, "Workflow execution failed", "{name}");
    }
    let trusted = Base.resolve("get", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &[],
            },
        )
        .unwrap();
    let binding = Host {
        root: root.clone(),
        store: store.clone(),
    }
    .bind(&workflow)
    .unwrap();
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/kv-get").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({"key":"k"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let error = binding
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext::default(),
            &noko_workflow::model::WorkflowId::new("wrong").unwrap(),
        )
        .await
        .unwrap_err();
    assert_eq!(error.0, "invalid or unauthorized workflow");
    let denied = PluginExecutionRequest {
        input: json!({"scope":"forbidden", "key":"k", "value":99}),
        ..request.clone()
    };
    let set_target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/kv-set").unwrap(),
    };
    let error = binding
        .execute_for_workflow(
            &set_target,
            &denied,
            PluginAuthoredContext::default(),
            &workflow.definition.authored().id,
        )
        .await
        .unwrap_err();
    assert_eq!(error.0, "invalid or unauthorized KV operation");
    let forbidden = provider
        .execute_workflow(&principal, input("forbidden-get"))
        .await
        .unwrap();
    let forbidden_snapshot = store
        .load(&SessionId::new(&forbidden.session_id).unwrap())
        .unwrap();
    assert_eq!(
        forbidden_snapshot.executions[0]
            .accepted_output
            .as_ref()
            .unwrap()["found"],
        false
    );
    let read = provider
        .execute_workflow(&principal, input("get"))
        .await
        .unwrap();
    let snapshot = store
        .load(&SessionId::new(&read.session_id).unwrap())
        .unwrap();
    assert_eq!(
        snapshot.executions[0].accepted_output.as_ref().unwrap()["value"],
        42
    );
    request.cancel.cancel();
    let error = binding
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext::default(),
            &workflow.definition.authored().id,
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("cancel"));
    std::fs::remove_dir_all(root).unwrap();
}

struct External(
    std::sync::atomic::AtomicUsize,
    std::sync::atomic::AtomicBool,
);
impl External {
    fn check(&self, target: &AuthorizedPluginTarget, request: &PluginExecutionRequest) {
        if self.1.load(std::sync::atomic::Ordering::SeqCst) {
            assert!(
                matches!(target, AuthorizedPluginTarget::ManifestAction { package_id, action_name, version, integrity_digest } if package_id == "sample" && action_name == "run" && version == "1.0.0" && integrity_digest == "digest")
            );
            assert_eq!(request.operation_id, "verify");
            assert_eq!(request.input, json!({"input":true}));
            assert_eq!(
                request.attachments,
                vec![ProjectedAttachment {
                    value: json!("attachment")
                }]
            );
            assert!(request.cancel.is_cancelled());
        }
    }
}
impl PluginResolver for External {
    fn resolve(&self, target: &AuthorizedPluginTarget) -> Result<PluginAction, PluginError> {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(PluginAction {
            target: target.clone(),
        })
    }
}
impl PluginExecutor for External {
    fn execute<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.check(target, request);
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!("external"),
            })
        })
    }
    fn execute_configured<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        configuration: Option<&'a serde_json::Map<String, Value>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.check(target, request);
        if self.1.load(std::sync::atomic::Ordering::SeqCst) {
            assert!(configuration.is_some());
        }
        Box::pin(async move {
            if let Some(config) = configuration {
                assert_eq!(config["key"], "authored");
            }
            Ok(NodeOutcome {
                output: json!("configured"),
            })
        })
    }
    fn execute_authored<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.check(target, request);
        if self.1.load(std::sync::atomic::Ordering::SeqCst) {
            assert!(authored.config.is_some());
        }
        Box::pin(async move {
            if let Some(config) = authored.config {
                assert_eq!(config["key"], "authored");
                assert_eq!(authored.version, Some("1.0.0"));
            }
            Ok(NodeOutcome {
                output: json!("authored"),
            })
        })
    }
    fn execute_with_events<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        events: Option<Arc<dyn PluginEventSink>>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.check(target, request);
        Box::pin(async {
            if let Some(events) = events {
                events
                    .emit(PluginExecutionEvent {
                        kind: "progress".into(),
                        payload: json!({"amount": 7}),
                    })
                    .await?;
            }
            Ok(NodeOutcome {
                output: json!("events"),
            })
        })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        target: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.check(target, request);
        if self.1.load(std::sync::atomic::Ordering::SeqCst) {
            assert!(authored.config.is_some());
        }
        Box::pin(async move {
            if let Some(config) = authored.config {
                assert_eq!(config["key"], "authored");
                assert_eq!(authored.version, Some("1.0.0"));
                assert_eq!(workflow_id.as_str(), "flow");
            }
            Ok(NodeOutcome {
                output: json!("workflow"),
            })
        })
    }
}
struct ExternalBase(Arc<External>, bool);
impl ExecutionFactory for ExternalBase {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        if name != "external-only" && name != "mixed" {
            return Base.resolve(name, instance);
        }
        let mixed = name == "mixed";
        let mut nodes = vec![
            json!({"id":"external","kind":"plugin","pluginId":"sample/run","version":"1.0.0","config":{"key":"authored"}}),
        ];
        let mut steps =
            vec![json!({"id":if mixed { "external" } else { "solo" },"nodeId":"external"})];
        let mut transitions = vec![];
        if mixed {
            nodes.push(json!({"id":"mixed-data","kind":"plugin","pluginId":"noko/json-compose"}));
            steps.push(json!({"id":"mixed-data","nodeId":"mixed-data"}));
            transitions.push(
                json!({"fromStepId":"external","target":{"kind":"local","toStepId":"mixed-data"}}),
            );
        }
        Ok(TrustedWorkflow {
            name: name.into(),
            definition: WorkflowDefinition::materialize(
                serde_json::from_value(
                    json!({"id":"flow", "nodes":nodes,"steps":steps,"transitions":transitions}),
                )
                .unwrap(),
            )
            .unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog {
                allowed: [PluginId::new("noko/json-compose").unwrap()].into(),
            },
            actions: vec![ResolvedPluginAction {
                canonical_id: PluginId::new("sample/run").unwrap(),
                package_id: "sample".into(),
                action_name: "run".into(),
                version: "1.0.0".into(),
                integrity_digest: "digest".into(),
                manifest_root: "manifest".into(),
                entrypoint: "run".into(),
                enabled: true,
            }],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = Base.driver(workflow, payloads)?;
        if self.1 {
            driver.plugin_resolver = Some(self.0.clone());
        }
        driver.plugin_executor = Some(self.0.clone());
        Ok(driver)
    }
}
#[tokio::test]
async fn external_routes_preserve_base_ports() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-builtin-external-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let external = Arc::new(External(
        std::sync::atomic::AtomicUsize::new(0),
        std::sync::atomic::AtomicBool::new(false),
    ));
    let factory = BuiltinDispatchFactory::new(
        Arc::new(ExternalBase(external.clone(), true)),
        Arc::new(Host {
            root: root.clone(),
            store: store.clone(),
        }),
    );
    let trusted = Base.resolve("get", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &[],
            },
        )
        .unwrap();
    let driver = factory.driver(&workflow, &NodePayloads::new()).unwrap();
    let target = AuthorizedPluginTarget::ManifestAction {
        package_id: "sample".into(),
        action_name: "run".into(),
        version: "1.0.0".into(),
        integrity_digest: "digest".into(),
    };
    assert_eq!(
        driver
            .plugin_resolver
            .as_ref()
            .unwrap()
            .resolve(&target)
            .unwrap()
            .target,
        target
    );
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert_eq!(
        driver
            .plugin_executor
            .as_ref()
            .unwrap()
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext::default(),
                &workflow.definition.authored().id
            )
            .await
            .unwrap()
            .output,
        json!("workflow")
    );
    let executor = driver.plugin_executor.as_ref().unwrap();
    assert_eq!(
        executor.execute(&target, &request).await.unwrap().output,
        json!("external")
    );
    assert_eq!(
        executor
            .execute_configured(&target, &request, None)
            .await
            .unwrap()
            .output,
        json!("configured")
    );
    assert_eq!(
        executor
            .execute_authored(&target, &request, PluginAuthoredContext::default())
            .await
            .unwrap()
            .output,
        json!("authored")
    );
    assert_eq!(
        executor
            .execute_with_events(&target, &request, None)
            .await
            .unwrap()
            .output,
        json!("events")
    );
    assert_eq!(external.0.load(std::sync::atomic::Ordering::SeqCst), 1);
    let executor_only = BuiltinDispatchFactory::new(
        Arc::new(ExternalBase(external.clone(), false)),
        Arc::new(Host {
            root: root.clone(),
            store,
        }),
    );
    let mixed_driver = executor_only
        .driver(&workflow, &NodePayloads::new())
        .unwrap();
    assert_eq!(
        mixed_driver
            .plugin_resolver
            .as_ref()
            .unwrap()
            .resolve(&target)
            .unwrap()
            .target,
        target
    );
    assert_eq!(
        mixed_driver
            .plugin_executor
            .as_ref()
            .unwrap()
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext::default(),
                &workflow.definition.authored().id
            )
            .await
            .unwrap()
            .output,
        json!("workflow")
    );
    assert_eq!(external.0.load(std::sync::atomic::Ordering::SeqCst), 1);
    std::fs::remove_dir_all(root).unwrap();
}

#[path = "builtin_factory/extra.rs"]
mod extra;
