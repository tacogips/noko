#![forbid(unsafe_code)]
#![cfg(unix)]

use noko_sqlitex::turso::params;
use std::{
    fs::{self, DirBuilder},
    future::Future,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use async_graphql::{EmptySubscription, Request, Response, Schema, Value as GraphqlValue};
use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_clock::SystemClock;
use noko_graphql::{
    Scope,
    execution::{
        DirectDriverRegistration, ExecutionFactory, ExecutionMutation, ExecutionPrincipal,
        ExecutionQuery, ExecutionRejection, NativeDispatchFactory, NativeHost, NativeInputs,
        SqliteExecutionProvider, TrustedWorkflow,
    },
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_redact::Redactor;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredStdioExecutor, ObservedBackendEvent,
        driver::{DispatchDriver, DispatchNode},
    },
    runner::{
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy,
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    NodePayload, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot, StepExecution,
    ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

#[path = "native_execution/call.rs"]
mod call;
#[path = "native_execution/resume.rs"]
mod resume;

fn private_directory(path: &Path) -> PathBuf {
    DirBuilder::new().mode(0o700).create(path).unwrap();
    path.canonicalize().unwrap()
}

struct FixtureRoot(PathBuf);

impl FixtureRoot {
    fn new() -> Self {
        Self(private_directory(&std::env::temp_dir().join(format!(
            "noko-native-graphql-{}",
            uuid::Uuid::new_v4()
        ))))
    }
}

impl Drop for FixtureRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[derive(Default)]
struct Observations {
    mismatch: AtomicUsize,
    native_inputs: AtomicUsize,
    #[cfg(target_os = "linux")]
    broker_inputs: AtomicUsize,
    native_command_admissions: AtomicUsize,
    subprocesses: AtomicUsize,
    fallback_launches: AtomicUsize,
    ordinary_sessions: Mutex<Vec<SessionId>>,
}

struct FixtureHost {
    root: PathBuf,
    seen: Arc<Observations>,
}

#[cfg(target_os = "linux")]
struct UnusedBrokerPort;
#[cfg(target_os = "linux")]
impl noko_adapter::LinuxBrokerPort for UnusedBrokerPort {
    fn execute<'a>(
        &'a self,
        _: noko_adapter::LinuxBrokerExecution<'a>,
    ) -> Pin<Box<dyn Future<Output = noko_adapter::LinuxBrokerReport> + Send + 'a>> {
        unreachable!("mismatched target must fail before calling the broker")
    }
}

impl NativeHost for FixtureHost {
    fn allow_legacy_unqualified_inputs(&self) -> bool {
        true
    }
    #[cfg(target_os = "linux")]
    fn linux_broker(
        &self,
        node: &NodeId,
    ) -> Result<Option<Arc<noko_adapter::LinuxBroker>>, ExecutionRejection> {
        assert_eq!(node.as_str(), "native");
        self.seen.broker_inputs.fetch_add(1, Ordering::SeqCst);
        let engine = noko_sandbox::mount_broker::HostEngineConfig::new(
            "/nonexistent/fixture-engine.sock".into(),
            0,
            0,
            noko_sandbox::mount_broker::EngineGeneration::new("fixture").unwrap(),
        )
        .unwrap();
        Ok(Some(Arc::new(
            noko_adapter::LinuxBroker::new(
                Arc::new(engine),
                ContainerRuntime::Podman,
                "/opt/noko-fixture/container".into(),
                Arc::new(UnusedBrokerPort),
            )
            .unwrap(),
        )))
    }
    fn inputs(&self, node: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        assert_eq!(node.as_str(), "native");
        self.seen.native_inputs.fetch_add(1, Ordering::SeqCst);
        let runner_path = PathBuf::from("/opt/noko-fixture/container");
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                runner_path,
                ["fixture:local".into()],
            )
            .unwrap();
        inventory
            .register(
                ContainerRuntime::Docker,
                PathBuf::from("/opt/noko-fixture/container"),
                ["fixture:local".into()],
            )
            .unwrap();
        let seen = self.seen.clone();
        Ok(NativeInputs {
            default_container: DefaultContainerOverrides::default(),
            inventory,
            config: NativeHostConfig {
                command: Arc::new(move || {
                    seen.native_command_admissions
                        .fetch_add(1, Ordering::SeqCst);
                    CommandSpec::new("/bin/cat")
                }),
                policy: SandboxPolicy {
                    backend: SandboxBackend::Container,
                    ipc: SandboxIpcProfile::GeneralCommand,
                    network: NetworkPolicy::Denied,
                    working_dir: self.root.join("work"),
                    read_paths: vec![],
                    write_paths: vec![],
                    deny_write_paths: Vec::new(),
                    credential_paths: vec![],
                    environment: Default::default(),
                },
                host: HostPaths {
                    app_root: self.root.join("app"),
                    owner_home: self.root.join("owner-home"),
                    state_dir: self.root.join("state"),
                },
                container: None,
                container_limits: ContainerLimits::default(),
                pool: Arc::new(
                    AdmissionPool::new(
                        &self.root.join("pool"),
                        1,
                        Duration::from_secs(1),
                        Duration::ZERO,
                    )
                    .unwrap(),
                ),
                weight: 1,
                timeout: Duration::from_secs(2),
                runner: self.seen.clone(),
                redactor: Redactor::new(),
                progress_event: Arc::new(|| unreachable!("runtime must never start")),
                lifecycle: Arc::new(NativeLifecycle::default()),
            },
        })
    }
}

impl ProcessRunner for Observations {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.subprocesses.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(ProcrunError::InvalidCommand("unexpected process".into())) })
    }
}

impl MonitoredStdioExecutor for Observations {
    fn execute_stdio_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        _: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.fallback_launches.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Err(AdapterError("unexpected base stdio launch".into())) })
    }
}

impl StepExecutionDriver for Observations {
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        // Stage through the caller's publication policy, which records the route.
        Box::pin(async move {
            let staged = self
                .execute_and_validate(step, snapshot, execution, cancel)
                .await?;
            Ok(output.validate_and_stage(step, staged.accepted_output)?)
        })
    }

    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        if step.step.node_id.as_str() != "ordinary" {
            self.fallback_launches.fetch_add(1, Ordering::SeqCst);
            return Box::pin(async { Err("unexpected base monitored launch".to_owned().into()) });
        }
        self.ordinary_sessions
            .lock()
            .unwrap()
            .push(snapshot.session_id.clone());
        Box::pin(async { Ok(stage(json!({"ordinary": true}))) })
    }

    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!("the dispatch output publishes the step")
    }
}

fn stage(output: Value) -> StagedStepOutput {
    StagedStepOutput {
        accepted_output: output,
        pending_route_publication: json!({}),
    }
}

struct FixtureOutput;

impl BackendEventReceipt for FixtureOutput {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Ok(()) })
    }
}

impl AttachmentProjector for FixtureOutput {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!("fixture does not project attachments")
    }
}

impl MonitoredOutput for FixtureOutput {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(stage(output))
    }

    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.node_id.as_str() == "ordinary").then(|| StepId::new("native").unwrap()))
    }
}

struct BaseFactory(Arc<Observations>);

impl ExecutionFactory for BaseFactory {
    fn resolve(&self, name: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        let (kind, payload) = match name {
            "host-command-timeout" => (
                "command",
                json!({"nodeType":"command","command":{"executable":"/bin/cat"},"timeoutMs":1000}),
            ),
            "command-selectorless" => (
                "command",
                json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"container"}}),
            ),
            "ordinary-only" | "command-concrete" | "command-call" => (
                "command",
                json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"container","container":{"runtime":"docker","image":"fixture:local","runnerPath":"/opt/noko-fixture/container"}}}),
            ),
            "command-default" => (
                "command",
                json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"container","container":"default"}}),
            ),
            "container-selectorless" => (
                "container",
                json!({"nodeType":"container","container":{"command":["/bin/cat"]}}),
            ),
            "container-default" => (
                "container",
                json!({"nodeType":"container","container":{"command":["/bin/cat"],"runtime":"default"}}),
            ),
            _ => unreachable!("unconfigured fixture workflow"),
        };
        let definition = if name == "command-call" {
            json!({"id":"native-fixture", "nodes":[
                {"id":"ordinary","kind":"agent"}, {"id":"native","kind":kind}
            ], "steps":[
                {"id":"ordinary","nodeId":"ordinary","transitions":[{"toStepId":"native"}]},
                {"id":"native","nodeId":"native","transitions":[
                    {"toStepId":"work","toWorkflowId":"native-callee","resumeStepId":"ordinary"}
                ]}
            ]})
        } else if name == "ordinary-only" {
            json!({"id":"native-fixture", "nodes":[
                {"id":"ordinary","kind":"agent"}, {"id":"native","kind":kind}
            ], "steps":[{"id":"ordinary","nodeId":"ordinary"}]})
        } else {
            json!({"id":"native-fixture", "nodes":[
                {"id":"ordinary","kind":"agent"}, {"id":"native","kind":kind}
            ], "transitions":[{"fromStepId":"ordinary","target":{"kind":"local","toStepId":"native"}}]})
        };
        let authored = serde_json::from_value(definition).unwrap();
        Ok(TrustedWorkflow {
            name: name.into(),
            definition: WorkflowDefinition::materialize(authored).unwrap(),
            payloads: [(NodeId::new("native").unwrap(), payload)].into(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }

    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let driver = DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: [
                (NodeId::new("ordinary").unwrap(), DispatchNode::Monitored),
                (NodeId::new("native").unwrap(), DispatchNode::Monitored),
            ]
            .into(),
            monitored: self.0.clone(),
            output: Arc::new(FixtureOutput),
            clock: Arc::new(SystemClock),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(FixtureOutput),
            distributed: None,
        };
        // A calling workflow needs the local publication receipts.
        if call::calls(workflow) {
            Ok(driver.with_local_routes(payloads).unwrap())
        } else {
            Ok(driver)
        }
    }

    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
        let input = if self.0.mismatch.load(Ordering::SeqCst) == 0 {
            payloads[&NodeId::new("native").unwrap()].clone()
        } else {
            json!({})
        };
        Ok(MonitoredDriver {
            nodes: [(
                NodeId::new("native").unwrap(),
                MonitoredConfig {
                    kind: MonitoredKind::Stdio {
                        executor: self.0.clone(),
                        policies: Default::default(),
                        policy_input: Default::default(),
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
            clock: Arc::new(SystemClock),
            receipt: Arc::new(FixtureOutput),
            observer: None,
            follow_up: None,
            workspace_probe: None,
            output: Arc::new(FixtureOutput),
        })
    }
}

fn authorized_request(name: &str) -> Request {
    mutation(name).data(ExecutionPrincipal::for_test(
        "fixture-owner",
        Scope::Operate,
        true,
    ))
}

fn mutation(name: &str) -> Request {
    Request::new(format!(
        "mutation {{ executeWorkflow(input: {{workflowName: \"{name}\", maxSteps: 2}}) {{ sessionId status }} }}"
    ))
}

fn assert_code(response: &Response, code: &str) {
    assert_eq!(response.errors.len(), 1, "{:?}", response.errors);
    assert_eq!(
        response.errors[0]
            .extensions
            .as_ref()
            .and_then(|e| e.get("code")),
        Some(&GraphqlValue::String(code.into())),
        "{:?}",
        response.errors
    );
}

#[tokio::test]
async fn authenticated_d22_admission_preserves_base_routes_and_fails_closed() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work"] {
        private_directory(&root.0.join(name));
    }
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    let factory = NativeDispatchFactory::new(
        Arc::new(BaseFactory(seen.clone())),
        Arc::new(FixtureHost {
            root: root.0.clone(),
            seen: seen.clone(),
        }),
    );
    let provider = Arc::new(SqliteExecutionProvider::new(
        store.clone(),
        Arc::new(factory),
        Arc::new(SystemClock),
    ));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();

    let unauthenticated = schema.execute(mutation("command-default")).await;
    assert!(!unauthenticated.errors.is_empty());
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 0);

    seen.mismatch.store(1, Ordering::SeqCst);
    let mismatch = schema.execute(authorized_request("command-default")).await;
    assert_code(&mismatch, "INVALID_EXECUTION");
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 0);
    seen.mismatch.store(0, Ordering::SeqCst);

    let missing = schema.execute(authorized_request("command-default")).await;
    assert_code(&missing, "INVALID_EXECUTION");
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 1);
    assert_eq!(seen.native_command_admissions.load(Ordering::SeqCst), 0);
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());

    let registry = root.0.join("app/containers.toml");
    fs::write(&registry, "default='fixture'\n[profiles.fixture]\nruntime='apple-container'\nimage='fixture:local'\nrunnerPath='/opt/noko-fixture/container'\n").unwrap();
    fs::set_permissions(&registry, fs::Permissions::from_mode(0o600)).unwrap();

    // Apple Container is rejected during binding before any route dispatch.
    for name in [
        "command-selectorless",
        "command-default",
        "container-selectorless",
        "container-default",
    ] {
        let response = schema.execute(authorized_request(name)).await;
        assert_code(&response, "INVALID_EXECUTION");
        assert_eq!(
            response.errors[0].message,
            "Apple Container is not admitted"
        );
        assert!(seen.ordinary_sessions.lock().unwrap().is_empty());
    }
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 5);
    assert_eq!(seen.native_command_admissions.load(Ordering::SeqCst), 0);
    #[cfg(target_os = "linux")]
    assert_eq!(seen.broker_inputs.load(Ordering::SeqCst), 0);
    assert_eq!(seen.subprocesses.load(Ordering::SeqCst), 0);
    assert_eq!(seen.fallback_launches.load(Ordering::SeqCst), 0);
}

/// P7-11: the rejection of an authored host command node names the node and the
/// rule instead of the timeout route that exposed it.
#[tokio::test]
async fn host_command_node_rejection_names_the_node_and_rule() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work"] {
        private_directory(&root.0.join(name));
    }
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    let provider = Arc::new(SqliteExecutionProvider::new(
        store,
        Arc::new(NativeDispatchFactory::new(
            Arc::new(BaseFactory(seen.clone())),
            Arc::new(FixtureHost {
                root: root.0.clone(),
                seen: seen.clone(),
            }),
        )),
        Arc::new(SystemClock),
    ));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let response = schema
        .execute(authorized_request("host-command-timeout"))
        .await;
    assert_code(&response, "INVALID_EXECUTION");
    let message = &response.errors[0].message;
    assert!(
        message.starts_with("Command node native is rejected"),
        "{message}"
    );
    assert!(
        message.contains("host command nodes are not executed"),
        "{message}"
    );
    assert!(message.contains("P7-11"), "{message}");
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 0);
    assert_eq!(seen.subprocesses.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn direct_payload_mismatch_is_rejected_before_host_binding() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work"] {
        private_directory(&root.0.join(name));
    }
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    seen.mismatch.store(1, Ordering::SeqCst);
    let factory = NativeDispatchFactory::new(
        Arc::new(BaseFactory(seen.clone())),
        Arc::new(FixtureHost {
            root: root.0.clone(),
            seen: seen.clone(),
        }),
    );
    let provider = Arc::new(SqliteExecutionProvider::new(
        store,
        Arc::new(factory),
        Arc::new(SystemClock),
    ));
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let response = schema.execute(authorized_request("command-default")).await;
    assert_code(&response, "INVALID_EXECUTION");
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn composed_native_routes_preserve_exact_direct_claim_authority() {
    let root = FixtureRoot::new();
    for name in ["db", "app", "owner-home", "state", "work", "locks"] {
        private_directory(&root.0.join(name));
    }
    let registry = root.0.join("app/containers.toml");
    fs::write(&registry, "default='fixture'\n[profiles.fixture]\nruntime='apple-container'\nimage='fixture:local'\nrunnerPath='/opt/noko-fixture/container'\n").unwrap();
    fs::set_permissions(&registry, fs::Permissions::from_mode(0o600)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.0.join("db")).unwrap(),
    ));
    let seen = Arc::new(Observations::default());
    let factory = Arc::new(NativeDispatchFactory::new(
        Arc::new(BaseFactory(seen.clone())),
        Arc::new(FixtureHost {
            root: root.0.clone(),
            seen: seen.clone(),
        }),
    ));
    let locks = Arc::new(
        noko_retention::exec_lock::SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&root.0.join("locks"), true, None).unwrap(),
            root.0.join("runtime-message-log.sqlite"),
        ),
    );
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), Arc::new(SystemClock))
            .with_execution_locks(locks.clone())
            .with_direct_driver(
                DirectDriverRegistration::new("fixture-direct".into(), seen.clone()).unwrap(),
            ),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let _ = schema.execute(authorized_request("ordinary-only")).await;
    let id = seen
        .ordinary_sessions
        .lock()
        .unwrap()
        .pop()
        .expect("ordinary route executed");
    let (_, snapshot) = store
        .load_owned_snapshot(&id, "fixture-owner")
        .unwrap()
        .unwrap();
    let executions = snapshot
        .executions
        .iter()
        .map(|entry| entry.execution_id.clone())
        .collect::<Vec<_>>();
    assert!(
        store
            .direct_route_history_matches(&id, "fixture-owner", &executions, "fixture-direct")
            .unwrap()
    );
    let claimed: bool = store
        .immediate_transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
                    params![id.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        })
        .unwrap();
    assert!(
        claimed,
        "eligible registered ordinary route must be claimed"
    );
    let _ = schema.execute(authorized_request("command-concrete")).await;
    let id = seen.ordinary_sessions.lock().unwrap().pop().unwrap();
    let (_, snapshot) = store
        .load_owned_snapshot(&id, "fixture-owner")
        .unwrap()
        .unwrap();
    let executions = snapshot
        .executions
        .iter()
        .map(|entry| entry.execution_id.clone())
        .collect::<Vec<_>>();
    assert_eq!(executions.len(), 2);
    assert!(
        !store
            .direct_route_history_matches(&id, "fixture-owner", &executions, "fixture-direct")
            .unwrap()
    );
    let identities: Vec<Option<String>> = store.immediate_transaction(|tx| {
        executions.iter().map(|execution| {
            tx.connection().query_row(
                "SELECT identity FROM workflow_execution_routes WHERE session_id=?1 AND execution_id=?2",
                params![id.as_str(), execution.as_str()], |row| row.get(0),
            ).map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        }).collect()
    }).unwrap();
    assert_eq!(
        identities,
        vec![
            Some("fixture-direct".into()),
            Some("noko:dispatch:v1".into())
        ]
    );
    let claimed: bool = store
        .immediate_transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
                    params![id.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        })
        .unwrap();
    // The container command is run by the host dispatch table under the claim,
    // so it is resumable; it does not take the direct driver's identity.
    assert!(claimed, "a container command run must be claimed");
    assert_eq!(seen.subprocesses.load(Ordering::SeqCst), 0);

    let apple = schema.execute(authorized_request("command-default")).await;
    assert_code(&apple, "INVALID_EXECUTION");
    assert_eq!(apple.errors[0].message, "Apple Container is not admitted");
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());
    assert_eq!(seen.subprocesses.load(Ordering::SeqCst), 0);
    assert_eq!(seen.fallback_launches.load(Ordering::SeqCst), 0);

    // A different object with the same registration identity cannot inherit the binding.
    let other = Arc::new(Observations::default());
    let wrong = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, Arc::new(SystemClock))
            .with_execution_locks(locks)
            .with_direct_driver(
                DirectDriverRegistration::new("fixture-direct".into(), other).unwrap(),
            ),
    );
    let wrong_schema = Schema::build(
        ExecutionQuery(wrong.clone()),
        ExecutionMutation(wrong),
        EmptySubscription,
    )
    .finish();
    // An unrelated registered driver cannot claim the ordinary monitored step,
    // and a run that cannot be claimed cannot resume, so it is not launched.
    let refused = wrong_schema
        .execute(authorized_request("ordinary-only"))
        .await;
    assert_code(&refused, "INVALID_EXECUTION");
    assert!(
        refused.errors[0]
            .message
            .contains("cannot run under a durable claim"),
        "{}",
        refused.errors[0].message
    );
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());
}
