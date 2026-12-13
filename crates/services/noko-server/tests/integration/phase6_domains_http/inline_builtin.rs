#[path = "inline_builtin/array_gather_test.rs"]
mod array_gather_test;
#[path = "inline_builtin/catalog_handover_test.rs"]
mod catalog_handover_test;
use super::*;
#[path = "inline_builtin/cancellation_test.rs"]
mod cancellation_test;
#[path = "inline_builtin/container_test.rs"]
mod container_test;
#[path = "inline_builtin/placed_resume_test.rs"]
mod placed_resume_test;
#[path = "inline_builtin/work_lifecycle_test.rs"]
mod work_lifecycle_test;
use noko_adapter::workflow_plugin::{
    WorkflowCommand,
    data::{DataConfig, DataConfigProvider},
};
use noko_clock::{Clock, SystemClock};
use noko_distributed::model::{JobOutcome, JobResult, NodeRequest};
use noko_graphql::{
    GraphqlProviderBundle,
    execution::{ExecutionFactory, ExecutionRejection, NativeHost, NativeInputs},
};
use noko_plugin::{
    invocation::ScopeSet, launcher::PluginLaunchHost, lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::{BrowserBridge, BrowserError, GuardedFetch, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    catalog::{Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader, ResolveError},
    compact::closure_revision,
    mutable::MutableRegistry,
};
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
        placed::{DistributedNodeExecutor, PlacedExecutionError},
    },
    runner::{
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_server::builtin_execution::{
    BuiltinPorts, InlineCatalogFactory, InlineDispatchPorts, InlineServerPorts, WorkflowGrants,
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    NodePayload, PluginExecutionRequest, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowId, policy::resolve_stall_recovery},
    plugin::{AuthorizedPluginTarget, PluginCatalog},
    validate::ValidatedStep,
};
use std::{collections::BTreeMap, future::Future, pin::Pin, time::Duration};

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
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        // The gather fixture may declare a step after its join.
        let tail_after_join = snapshot.metadata["_nokoRecoveryWitness"]["definition"]["nodes"]
            .as_array()
            .is_some_and(|nodes| nodes.iter().any(|node| node["id"] == "tail"));
        Ok(match step.step.id.as_str() {
            "join" if tail_after_join => Some(StepId::new("tail").unwrap()),
            "set" => Some(StepId::new("external").unwrap()),
            "external" => Some(StepId::new("placed").unwrap()),
            "placed" => Some(StepId::new("get").unwrap()),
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
impl NativeHost for Ports {
    fn allow_legacy_unqualified_inputs(&self) -> bool {
        true
    }
    fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        unreachable!()
    }
}
impl DataConfigProvider for Ports {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        unreachable!()
    }
}
#[derive(Clone)]
struct NoBrowser;
impl BrowserBridge for NoBrowser {
    fn render<'a, F: GuardedFetch + Sync>(
        &'a self,
        _: &'a str,
        _: Duration,
        _: usize,
        _: &'a mut Mediator<'_, F>,
    ) -> Pin<Box<dyn Future<Output = Result<String, BrowserError>> + Send + 'a>> {
        unreachable!()
    }
}
#[derive(Default)]
struct Remote(Mutex<Vec<NodeRequest>>);
impl DistributedNodeExecutor for Remote {
    fn execute(
        &self,
        request: NodeRequest,
        _: Option<chrono::DateTime<chrono::Utc>>,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<JobResult, PlacedExecutionError>> + Send + '_>> {
        self.0.lock().unwrap().push(request);
        Box::pin(async {
            Ok(JobResult {
                outcome: JobOutcome::Succeeded,
                output: json!({"remote":true}),
                artifacts: vec![],
                error: None,
            })
        })
    }
}

struct VerifiedReader(String);
impl PackageReader for VerifiedReader {
    fn read_verified(&self, _: &CatalogPackage, _: &str) -> Result<Vec<u8>, CatalogError> {
        Err(CatalogError::InvalidSource)
    }
    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        _: &str,
        visit: &mut dyn FnMut(&noko_fsafe::Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        let verify = || {
            if closure_revision(&package.root).ok().as_ref() == Some(&self.0) {
                Ok(())
            } else {
                Err(CatalogError::Resolve(ResolveError::DigestMismatch))
            }
        };
        verify()?;
        visit(&noko_fsafe::Root::open(&package.root, true, None)?)?;
        verify()
    }
}

struct ExternalAgent;
impl MonitoredNodeAdapter for ExternalAgent {
    fn execute_monitored<'a>(
        &'a self,
        payload: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            Ok(NodeOutcome {
                output: json!({"prompt": payload.input["promptTemplate"]}),
            })
        })
    }
}
struct Receipt;
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        unreachable!()
    }
}

#[tokio::test]
async fn catalog_http_executes_local_kv_and_placed_builtin() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let project = root.join("project");
    let workflow_dir = project.join(".noko/workflows/fixture");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[
            {"id":"set","kind":"plugin","pluginId":"noko/kv-set"},
            {"id":"external","kind":"agent"},
            {"id":"placed","kind":"plugin","pluginId":"noko/json-compose","placement":{"target":{},"workspace":"fixture"}},
            {"id":"get","kind":"plugin","pluginId":"noko/kv-get"}
        ], "steps":[{"id":"set","nodeId":"set"},{"id":"external","nodeId":"external"},{"id":"placed","nodeId":"placed"},{"id":"get","nodeId":"get"}],
        "transitions":[{"fromStepId":"set","target":{"kind":"local","toStepId":"external"}},{"fromStepId":"external","target":{"kind":"local","toStepId":"placed"}},{"fromStepId":"placed","target":{"kind":"local","toStepId":"get"}}]
    })).unwrap()).unwrap();
    // The higher-ranked project has the same ID but must not receive user-origin authority.
    let user_workflow_dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&user_workflow_dir).unwrap();
    let package = root.join("installed");
    let base_dir = package.join("base");
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/locks")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/transactions")).unwrap();
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("temporary")).unwrap();
    std::fs::create_dir_all(&base_dir).unwrap();
    let mut base: Value =
        serde_json::from_slice(&std::fs::read(workflow_dir.join("workflow.json")).unwrap())
            .unwrap();
    base["id"] = json!("base");
    base["nodeRegistry"] = json!([{"id":"external", "nodeFile":"node.json"}]);
    std::fs::write(
        base_dir.join("workflow.json"),
        serde_json::to_vec(&base).unwrap(),
    )
    .unwrap();
    std::fs::write(
        base_dir.join("node.json"),
        br#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#,
    )
    .unwrap();
    std::fs::write(base_dir.join("prompt.txt"), "inherited payload").unwrap();
    std::fs::write(
        user_workflow_dir.join("workflow.json"),
        br#"{"id":"fixture","extends":"base","nodeRegistry":[{"id":"external","nodeRef":{"workflowId":"base","nodeId":"external"}}]}"#,
    )
    .unwrap();
    std::fs::write(
        workflow_dir.join("workflow.json"),
        serde_json::to_vec(&json!({
            "id":"fixture", "nodes":[{"id":"wrong","kind":"plugin","pluginId":"noko/json-compose"}],
            "steps":[{"id":"wrong","nodeId":"wrong"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let mutable = MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary"));
    let revision = closure_revision(&package).unwrap();
    let catalog = Arc::new(
        Catalog::new(project, root.clone(), mutable)
            .with_packages(vec![CatalogPackage {
                scope: CatalogScope::User,
                root: package,
                manifest: PackageManifestView {
                    name: "parent-package".into(),
                    version: "1".into(),
                    kind: PackageKind::Workflow,
                    workflows: vec![WorkflowEntry {
                        id: "base".into(),
                        path: "base".into(),
                    }],
                    integrity: IntegrityStatus::Verified,
                    plugin_actions: vec![],
                },
            }])
            .with_package_reader(Arc::new(VerifiedReader(revision))),
    );
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let remote = Arc::new(Remote::default());
    let wid = WorkflowId::new("fixture").unwrap();
    let origin = catalog
        .resolve(&noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let factory = Arc::new(InlineCatalogFactory {
        catalog: catalog.clone(),
        selectors: [("fixture".into(), (origin.clone(), wid.clone()))].into(),
        plugins: PluginCatalog {
            allowed: ["noko/kv-set", "noko/kv-get", "noko/json-compose"]
                .into_iter()
                .map(|x| PluginId::new(x).unwrap())
                .collect(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: Some(Arc::new({
                let clock = clock.clone();
                let package = root.join("installed");
                let moved_package = root.join("installed-moved");
                move |_, payloads| {
                    let input = payloads
                        .get(&NodeId::new("external").unwrap())
                        .unwrap()
                        .clone();
                    std::fs::rename(&package, &moved_package).unwrap();
                    Ok(MonitoredDriver {
                        nodes: [(
                            NodeId::new("external").unwrap(),
                            MonitoredConfig {
                                kind: MonitoredKind::Agent {
                                    adapter: Arc::new(ExternalAgent),
                                    force_read_only: true,
                                },
                                payload: NodePayload {
                                    input,
                                    tool_policy: ToolPolicy {
                                        preset: ToolPolicyPreset::Default,
                                    },
                                },
                                stall: resolve_stall_recovery(None, None, None, None),
                                deadline: None,
                                teardown_timeout: Duration::from_secs(1),
                            },
                        )]
                        .into(),
                        clock: clock.clone(),
                        receipt: Arc::new(Receipt),
                        observer: None,
                        follow_up: None,
                        workspace_probe: None,
                        output: Arc::new(Ports),
                    })
                }
            })),
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: Some(remote.clone()),
            inputs: [
                (
                    (origin.clone(), wid.clone(), NodeId::new("set").unwrap()),
                    json!({"key":"k","value":42}),
                ),
                (
                    (origin.clone(), wid.clone(), NodeId::new("get").unwrap()),
                    json!({"key":"k"}),
                ),
            ]
            .into(),
        },
    });
    let resolved = factory.resolve("fixture", None).unwrap();
    assert_eq!(
        resolved
            .payloads
            .get(&NodeId::new("external").unwrap())
            .unwrap()["promptTemplate"],
        "inherited payload"
    );
    let launch_root = root.clone();
    let make_builtins = || BuiltinPorts {
        root: root.clone(),
        grants: [(
            (origin.clone(), wid.clone()),
            WorkflowGrants {
                caller_ceiling: ScopeSet::default(),
                ..Default::default()
            },
        )]
        .into(),
        command: None,
        data_config: Arc::new(Ports),
        store: store.clone(),
        clock: clock.clone(),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new({
            let launch_root = launch_root.clone();
            move || PluginLaunchHost {
                app_root: launch_root.clone(),
                owner_home: launch_root.clone(),
                worker_executable: launch_root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            }
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Ports),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(1),
    };
    let domains = Arc::new(full_profiles::Domains::default());
    let make_providers = || GraphqlProviderBundle {
        registry: Arc::new(Registry::default()),
        plugins: Arc::new(GraphPlugin::default()),
        routines: Arc::new(RoutineProvider::new(
            store.clone(),
            root.join("events"),
            root.to_str().unwrap().to_owned(),
            None,
            None,
        )),
        definition: Arc::new(DefinitionProvider::new(
            store.clone(),
            Arc::new(Authority(Mutex::new(vec![]))),
        )),
        handover: Arc::new(Provider::default()),
        execution: Arc::new(noko_graphql::execution::SqliteExecutionProvider::new(
            store.clone(),
            factory.clone(),
            clock.clone(),
        )),
        console: Arc::new(Console),
        configuration: Arc::new(Config),
        providers: domains.clone(),
    };
    let make_ports = |builtins| InlineServerPorts {
        profile: HostSurfaceProfile::ServeBrowser,
        providers: make_providers(),
        factory: factory.clone(),
        native: Arc::new(noko_server::builtin_execution::ServerNativeHost::new(
            BTreeMap::new(),
        )),
        builtins,
        restricted_machine: false,
        admission: ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        principals: Arc::new(Sources),
        identity: ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
    };
    let mut wrong_grants = make_builtins();
    wrong_grants.grants = [(
        ("competing-origin".into(), wid.clone()),
        WorkflowGrants::default(),
    )]
    .into();
    assert!(HttpApplication::with_inline_builtin_execution(make_ports(wrong_grants)).is_err());
    let app = Arc::new(
        HttpApplication::with_inline_builtin_execution(make_ports(make_builtins())).unwrap(),
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = tokio::spawn(serve(
        listener,
        app,
        ConnectionLimits::default(),
        stop.clone(),
    ));
    let (_, response) = post(address, "Authorization: Bearer operate\r\n", "mutation { executeWorkflow(input: {workflowName: \"fixture\", maxSteps: 4, stallRecovery: {enabled: true, checkIntervalSeconds: 5, stallThresholdSeconds: 5}}) { sessionId status } }").await;
    assert!(response.get("errors").is_none(), "{response}");
    assert_eq!(response["data"]["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(
        response["data"]["executeWorkflow"]["sessionId"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let (_, snapshot) = store.load_owned_snapshot(&id, "fixture").unwrap().unwrap();
    assert_eq!(snapshot.executions.len(), 4);
    assert_eq!(
        snapshot.executions[3].accepted_output.as_ref().unwrap()["value"],
        42
    );
    assert_eq!(
        snapshot.executions[1].accepted_output.as_ref().unwrap()["prompt"],
        "inherited payload"
    );
    {
        let remote = remote.0.lock().unwrap();
        assert_eq!(remote.len(), 1);
        assert_eq!(
            remote[0].plugin_id.as_ref().unwrap().as_str(),
            "noko/json-compose"
        );
        assert_eq!(remote[0].placement.workspace, "fixture");
        assert!(matches!(
            remote[0].preflight_plugin_target,
            Some(AuthorizedPluginTarget::BuiltIn { .. })
        ));
    }
    std::fs::rename(root.join("installed-moved"), root.join("installed")).unwrap();
    let workflow_path = user_workflow_dir.join("workflow.json");
    let original: Value = serde_json::from_slice(&std::fs::read(&workflow_path).unwrap()).unwrap();
    for (field, value) in [
        ("extends", json!("other")),
        (
            "nodeRegistry",
            json!([{ "id": "external", "kind": "task", "nodeFile": "node.json" }]),
        ),
    ] {
        let mut unsupported = original.clone();
        unsupported[field] = value;
        std::fs::write(&workflow_path, serde_json::to_vec(&unsupported).unwrap()).unwrap();
        assert!(
            factory.resolve("fixture", None).is_err(),
            "accepted {field}"
        );
    }
    stop.cancel();
    server.await.unwrap().unwrap();
}
