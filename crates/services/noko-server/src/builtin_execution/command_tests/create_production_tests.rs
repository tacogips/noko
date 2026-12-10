use super::media_dispatch_tests::Ports;
use super::*;
use crate::workflow_ops::{CreateHostResources, CreatePolicy, PinnedWorkflow, WorkflowOpsGrant};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
    service::RegistryService,
};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{WorkflowRunner, execution::SequentialRun},
};
use noko_session::{SessionId, SessionSnapshot, SessionStore, StoreError};
use noko_workflow::validate::ValidationContext;
use std::{
    collections::{BTreeSet, HashMap},
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
};

struct Process(AtomicUsize);
impl ProcessRunner for Process {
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
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        self.0.fetch_add(1, Ordering::SeqCst);
        let stdin = spec.stdin.unwrap_or_default();
        let stdout = if stdin.is_empty() {
            b"child".to_vec()
        } else {
            let input: Value = serde_json::from_slice(&stdin).unwrap();
            serde_json::to_vec(&json!({"id":input["id"],"nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"n","nodeId":"n"}]})).unwrap()
        };
        Box::pin(async move {
            ProcessReport {
                result: Ok(RunResult {
                    stdout_retained_bytes: stdout.len() as u64,
                    stdout,
                    exit_code: 0,
                    ..Default::default()
                }),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
struct Owned {
    store: Arc<SqliteStore>,
    admission: Value,
}
impl SessionStore for Owned {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        match self.store.load(&snapshot.session_id) {
            Err(StoreError::NotFound) => self.store.create_owned_snapshot_with_admission(
                snapshot,
                "owner",
                "flow",
                &self.admission,
            ),
            _ => self.store.save(snapshot),
        }
    }
}
#[tokio::test]
async fn create_catalog_native_and_authority_denial() {
    use noko_runner::dispatch::ObservedBackendEvent;
    use noko_sandbox::{
        AdmissionPool, ContainerLimits, HostPaths, NetworkPolicy, SandboxBackend,
        SandboxIpcProfile, SandboxPolicy,
    };
    use std::os::unix::fs::PermissionsExt;
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let registry_root = root.join("temporary-workflows");
    for path in [
        ".registry-state/locks",
        ".registry-state/transactions",
        "flow",
    ] {
        std::fs::create_dir_all(registry_root.join(path)).unwrap();
    }
    for path in [".registry-state", ".registry-state/transactions"] {
        std::fs::set_permissions(
            registry_root.join(path),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
    }
    std::fs::write(registry_root.join("flow/workflow.json"), br#"{"id":"flow","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/workflow-create-register-run"}],"steps":[{"id":"n","nodeId":"n"}]}"#).unwrap();
    for path in [
        "project",
        "history",
        "native-app",
        "native-home",
        "native-state",
        "native-work",
    ] {
        std::fs::create_dir(root.join(path)).unwrap();
    }
    std::fs::set_permissions(
        root.join("native-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let registry = MutableRegistry::with_history_home(
        registry_root.clone(),
        root.clone(),
        root.join("history"),
    );
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        registry.clone(),
    ));
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.unwrap();
    let pin = PinnedWorkflow {
        origin_id: source.origin_id,
        mutable_registry_digest: source.mutable_registry_digest,
        definition_revision: source.definition_revision,
    };
    let service = Arc::new(RegistryService::with_shared_catalog(
        registry.clone(),
        catalog.clone(),
    ));
    let process = Arc::new(Process(AtomicUsize::new(0)));
    let pool = Arc::new(
        AdmissionPool::new(
            &root.join("native-pool"),
            1,
            Duration::from_secs(2),
            Duration::ZERO,
        )
        .unwrap(),
    );
    let native_root = root.clone();
    let bad_route = Arc::new(AtomicBool::new(false));
    let native_bad_route = bad_route.clone();
    let native_process = process.clone();
    let native = Arc::new(move || noko_adapter::NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/cat")),
        policy: SandboxPolicy {
            backend: SandboxBackend::Seatbelt,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: native_root.join("native-work"),
            read_paths: vec![],
            write_paths: if native_bad_route.load(Ordering::SeqCst) {
                vec![native_root.join("native-work")]
            } else {
                vec![]
            },
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: HashMap::new(),
        },
        host: HostPaths {
            app_root: native_root.join("native-app"),
            owner_home: native_root.join("native-home"),
            state_dir: native_root.join("native-state"),
        },
        container: None,
        container_limits: ContainerLimits::default(),
        pool: pool.clone(),
        weight: 1,
        timeout: Duration::from_secs(2),
        runner: native_process.clone(),
        redactor: noko_redact::Redactor::new(),
        progress_event: Arc::new(|| ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: Value::Null,
            observed_at: std::time::SystemTime::now().into(),
        }),
        lifecycle: Arc::new(noko_adapter::NativeLifecycle::default()),
    });
    let id = "noko/workflow-create-register-run";
    let generator_native = native.clone();
    let resources = Arc::new(CreateHostResources {
        owner: "owner".into(),
        origin: pin.origin_id.clone(),
        workflow: WorkflowId::new("flow").unwrap(),
        backend: "synthetic".into(),
        model: "test".into(),
        registry,
        service,
        generator: Arc::new(move || {
            let mut config = generator_native();
            config.policy.write_paths.clear();
            config
        }),
        child: native,
        timeout: Duration::from_secs(2),
        max_steps: 1,
        lock: Arc::new(tokio::sync::Mutex::new(())),
    });
    let op = WorkflowOpsGrant {
        owner: "owner".into(),
        workflow_id: WorkflowId::new("flow").unwrap(),
        pinned: Some(pin.clone()),
        allowed: BTreeSet::from([id.into()]),
        create: Some(CreatePolicy {
            backend_models: BTreeSet::from([("synthetic".into(), "test".into())]),
            id_prefix: "gen".into(),
            max_prompt_bytes: 100,
            host: Some(resources),
        }),
        private: None,
        nested_depth_remaining: 1,
    };
    let mut unprovisioned = op.clone();
    unprovisioned.create.as_mut().unwrap().host = None;
    let ceiling = ScopeSet::new([id]).unwrap();
    let flow = WorkflowId::new("flow").unwrap();
    assert!(
        crate::workflow_ops::create_port(crate::workflow_ops::CreatePortContext {
            grant: Some(&unprovisioned),
            ceiling: &ceiling,
            owner: Some("owner"),
            origin: &pin.origin_id,
            catalog_origin: Some(&pin.origin_id),
            workflow: &flow,
            catalog: Some(&catalog),
            store: host.ports.store.clone(),
            clock: host.ports.clock.clone(),
        })
        .unwrap()
        .is_none()
    );
    let mut grants = host
        .ports
        .grants
        .remove(&("origin".into(), WorkflowId::new("flow").unwrap()))
        .unwrap();
    grants.command = None;
    grants.caller_ceiling = ScopeSet::new([id]).unwrap();
    grants.workflow_ops = Some(op);
    host.ports.grants.insert(
        (pin.origin_id.clone(), WorkflowId::new("flow").unwrap()),
        grants,
    );
    let store = host.ports.store.clone();
    let clock = host.ports.clock.clone();
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [(
            "flow".into(),
            (pin.origin_id.clone(), WorkflowId::new("flow").unwrap()),
        )]
        .into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new(id).unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: [(
                (
                    pin.origin_id.clone(),
                    WorkflowId::new("flow").unwrap(),
                    noko_workflow::model::NodeId::new("n").unwrap(),
                ),
                json!({"prompt":"hello","backend":"synthetic","model":"test"}),
            )]
            .into(),
        },
    });
    let factory = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = factory.resolve("flow", None).unwrap();
    let validation = ValidationContext {
        catalog: &trusted.catalog,
        actions: &trusted.actions,
    };
    let runner = WorkflowRunner::default();
    let request = || PreflightRequest {
        definition: trusted.definition.clone(),
        payloads: &trusted.payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let workflow = runner.prepare(request(), &validation).unwrap().workflow;
    assert!(
        factory
            .driver_for_owner(
                &workflow,
                &trusted.payloads,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("wrong")
            )
            .is_err()
    );
    assert_eq!(process.0.load(Ordering::SeqCst), 0);
    let owned = Owned {
        store,
        admission: json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}}),
    };
    let mut denied = factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
        )
        .unwrap();
    if let noko_runner::dispatch::driver::DispatchNode::Plugin { input, .. } = denied
        .nodes
        .get_mut(&noko_workflow::model::NodeId::new("n").unwrap())
        .unwrap()
    {
        input["backend"] = json!("wrong");
    } else {
        panic!("expected plugin route")
    }
    let denied_runtime = SequentialRun {
        store: &owned,
        clock: clock.clone(),
        driver: &denied,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    assert!(
        runner
            .run_sequential(
                request(),
                &validation,
                SessionId::new("denied").unwrap(),
                &denied_runtime
            )
            .await
            .is_err()
    );
    assert_eq!(process.0.load(Ordering::SeqCst), 0);
    assert!(!std::fs::read_dir(&registry_root).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with("gen-")
    }));
    bad_route.store(true, Ordering::SeqCst);
    let invalid_driver = factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
        )
        .unwrap();
    let invalid_runtime = SequentialRun {
        store: &owned,
        clock: clock.clone(),
        driver: &invalid_driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    assert!(
        runner
            .run_sequential(
                request(),
                &validation,
                SessionId::new("invalid-route").unwrap(),
                &invalid_runtime
            )
            .await
            .is_err()
    );
    assert!(!std::fs::read_dir(&registry_root).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with("gen-")
    }));
    bad_route.store(false, Ordering::SeqCst);
    let driver = factory
        .driver_for_owner(
            &workflow,
            &trusted.payloads,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
        )
        .unwrap();
    let runtime = SequentialRun {
        store: &owned,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = runner
        .run_sequential(
            request(),
            &validation,
            SessionId::new("parent").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(
        result.executions[0].accepted_output.as_ref().unwrap()["generatedReceipt"]["status"],
        "completed"
    );
    assert_eq!(process.0.load(Ordering::SeqCst), 3);
}
