#![cfg(unix)]
use super::super::*;
use super::*;
use noko_adapter::workflow_plugin::data::DataConfig;
use noko_plugin::{
    invocation::PluginInvocationRegistry, lifecycle::PluginAdmission, manifest::Platform,
};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_publicweb::{
    browser::{BrowserError, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
};
use noko_session::{AdapterError, PluginExecutionRequest};
use noko_workflow::plugin::AuthorizedPluginTarget;
use serde_json::Value;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Dummy;
impl DataConfigProvider for Dummy {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        unreachable!()
    }
}
impl WorkflowCommand for Dummy {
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
struct Synthetic {
    started: tokio::sync::Notify,
    release: tokio::sync::Notify,
}
impl ProcessRunner for Synthetic {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert!(!spec.inherit_env);
            assert!(spec.deadline.is_some());
            self.started.notify_one();
            let result = tokio::select! {
                () = cancel.cancelled() => Err(ProcrunError::Cancelled),
                () = self.release.notified() => Ok(RunResult { stdout: b"synthetic".to_vec(), stdout_retained_bytes: 9, ..Default::default() }),
            };
            ProcessReport {
                result,
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
fn fixture() -> (
    tempfile::TempDir,
    ServerBuiltinHost<NoNetwork, NoBrowser>,
    Arc<Synthetic>,
    PathBuf,
) {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let exe = root.join("synthetic-executable");
    std::fs::write(&exe, b"fixture").unwrap();
    std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        noko_store_sqlite::schema::open(&root).unwrap(),
    ));
    let runner = Arc::new(Synthetic {
        started: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
    });
    let launch_root = root.clone();
    let grant = CommandGrant {
        executables: [exe.clone()].into(),
        working_roots: vec![root.clone()],
        base_directory: root.clone(),
        env_allowlist: ["SAFE".into()].into(),
        allow_templated_arguments: false,
        timeout_ceiling: Duration::from_secs(2),
        weight: 1,
    };
    let ports = BuiltinPorts {
        root: root.clone(),
        grants: [(
            ("origin".into(), WorkflowId::new("flow").unwrap()),
            WorkflowGrants {
                command: Some(grant),
                ..Default::default()
            },
        )]
        .into(),
        command: Some(CommandPorts {
            media_runner: None,
            runner: runner.clone(),
            pool: Arc::new(
                noko_sandbox::AdmissionPool::new(
                    &root.join("admission"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
        }),
        data_config: Arc::new(Dummy),
        store,
        clock: Arc::new(noko_clock::SystemClock),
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
        launch: Arc::new(move || PluginLaunchHost {
            app_root: launch_root.clone(),
            owner_home: launch_root.clone(),
            worker_executable: launch_root.join("unused"),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Dummy),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(2),
    };
    (temp, ServerBuiltinHost::new(ports).unwrap(), runner, exe)
}
use noko_graphql::execution::{NativeHost, NativeInputs};
use noko_runner::runner::{
    dispatch::MonitoredOutput,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, ProjectedAttachment, ProjectionError,
    SessionSnapshot, StepExecution,
};
use noko_workflow::{
    model::{NodeId, StepId},
    validate::ValidatedStep,
};

struct Ports;
impl AttachmentProjector for Ports {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        Err(ProjectionError::InvalidAttachment)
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
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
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

#[test]
fn production_catalog_factory_reads_exact_persisted_receipt() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::{MutableRegistry, PinOperation},
        service::RegistryService,
    };
    use std::{fs, os::unix::fs::PermissionsExt};

    let (temp, host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let directory = root.join("temporary-workflows");
    let state = directory.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(directory.join("sample")).unwrap();
    let original = br#"{"id":"sample","nodes":[{"id":"run","kind":"agent"}]}"#;
    let updated = br#"{"id":"sample","nodes":[{"id":"next","kind":"agent"}]}"#;
    fs::write(directory.join("sample/workflow.json"), original).unwrap();
    fs::create_dir(root.join("project")).unwrap();
    fs::create_dir(root.join("history")).unwrap();
    let registry =
        MutableRegistry::with_history_home(directory, root.clone(), root.join("history"));
    let opened = registry.open("sample", &|_| true).unwrap();
    let pin = noko_workflow::model::WorkflowSourcePin {
        origin_id: opened.origin_id,
        mutable_registry_digest: opened.mutable_registry_digest,
        definition_revision: opened.definition_revision,
    };
    let operation = PinOperation {
        operation_id: "operation".into(),
        owner: "owner".into(),
        session_id: "session".into(),
        execution_id: "execution".into(),
        step_id: "step".into(),
        origin_id: pin.origin_id.clone(),
        base_revision: pin.definition_revision.clone(),
        base_registry_digest: pin.mutable_registry_digest.clone(),
        request_sha256: "request".into(),
        new_revision: ring::digest::digest(&ring::digest::SHA256, updated)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect(),
    };
    let query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: Some(pin.origin_id.clone()),
        include_deactivated: false,
    };
    let service = RegistryService::with_catalog(
        registry.clone(),
        Catalog::new(root.join("project"), root.clone(), registry.clone()),
    );
    let receipt = service
        .update_definition_for_pin_with_receipt(&pin, &operation, &query, &|_| true, &|_| {
            Ok(updated.to_vec())
        })
        .unwrap();
    let catalog = Arc::new(Catalog::new(root.join("project"), root.clone(), registry));
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [(
            "sample".into(),
            (pin.origin_id.clone(), WorkflowId::new("sample").unwrap()),
        )]
        .into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: Default::default(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    struct Instances;
    impl TrustedInstanceProvider for Instances {
        fn apply(
            &self,
            identity: &str,
            _: &mut TrustedWorkflow,
        ) -> Result<String, ExecutionRejection> {
            if identity != "canonical" {
                return Err(invalid());
            }
            Ok("a".repeat(64))
        }
    }
    let instances = InstanceCatalogFactory {
        base: factory.clone(),
        instances: Arc::new(Instances),
    };
    let (_, digest) = instances
        .resolve_with_instance_digest("sample", Some("canonical"))
        .unwrap();
    assert_eq!(
        digest.as_deref(),
        Some("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    );
    assert!(
        instances
            .resolve_with_instance_digest("sample", Some("alias"))
            .is_err()
    );
    assert!(
        instances
            .resolve_with_instance_digest("sample", Some(""))
            .is_err()
    );
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    assert_eq!(composed.pin_receipt(&operation).unwrap(), Some(receipt));
    let mut forged = operation.clone();
    forged.owner = "forged".into();
    assert!(composed.pin_receipt(&forged).is_err());
    let mut unrelated = operation;
    unrelated.operation_id = "unrelated".into();
    assert_eq!(composed.pin_receipt(&unrelated).unwrap(), None);
}

/// Build the production catalog/runner composition around a synthetic apply fixture.
pub(crate) fn apply_driver(
    catalog: Arc<noko_registry::catalog::Catalog>,
    store: Arc<SqliteStore>,
    origin: String,
    grant: crate::workflow_ops::WorkflowOpsGrant,
    plugins: noko_workflow::validate::PluginCatalog,
    owner: &str,
    apply: Option<Arc<crate::workflow_ops::ApplyHostResources>>,
) -> (
    tempfile::TempDir,
    noko_runner::dispatch::driver::DispatchDriver,
) {
    use noko_workflow::validate::{DefaultValidator, ValidationContext};
    let (temp, host, _, _) = fixture();
    let mut ports = host.ports;
    ports.store = store;
    ports.grants = [(
        (origin.clone(), WorkflowId::new("example").unwrap()),
        WorkflowGrants {
            caller_ceiling: noko_plugin::invocation::ScopeSet::new(["noko/improve-workflow-apply"])
                .unwrap(),
            workflow_ops: Some(grant),
            workflow_apply: apply,
            ..Default::default()
        },
    )]
    .into();
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [(
            "example".into(),
            (origin, WorkflowId::new("example").unwrap()),
        )]
        .into(),
        plugins,
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), ports).unwrap();
    let trusted = composed.resolve("example", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test(owner),
        )
        .unwrap();
    (temp, driver)
}
