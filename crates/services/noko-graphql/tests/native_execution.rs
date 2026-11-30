#![cfg(unix)]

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
        ExecutionFactory, ExecutionMutation, ExecutionPrincipal, ExecutionQuery,
        ExecutionRejection, NativeDispatchFactory, NativeHost, NativeInputs,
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
    AdmissionPool, ContainerInventory, ContainerLimits, ContainerRuntime, EnvMap, HostPaths,
    NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, ExecutionStatus,
    NodeOutcome, NodePayload, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot,
    SessionStatus, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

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
    native_inputs: AtomicUsize,
    native_command_admissions: AtomicUsize,
    subprocesses: AtomicUsize,
    fallback_launches: AtomicUsize,
    ordinary_sessions: Mutex<Vec<SessionId>>,
}

struct FixtureHost {
    root: PathBuf,
    seen: Arc<Observations>,
}

impl NativeHost for FixtureHost {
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
        let seen = self.seen.clone();
        Ok(NativeInputs {
            environment: EnvMap::new(),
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
            "command-selectorless" => (
                "command",
                json!({"nodeType":"command","command":{"executable":"/bin/cat"},"sandbox":{"backend":"container"}}),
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
        let authored = serde_json::from_value(json!({
            "id":"native-fixture",
            "nodes":[{"id":"ordinary","kind":"agent"},{"id":"native","kind":kind}],
            "transitions":[{"fromStepId":"ordinary","target":{"kind":"local","toStepId":"native"}}]
        }))
        .unwrap();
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
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        Ok(DispatchDriver {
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
        })
    }

    fn monitored_driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<MonitoredDriver, ExecutionRejection> {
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
                        input: json!({}),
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
    mutation(name).data(ExecutionPrincipal {
        id: "fixture-owner".into(),
        locally_trusted: true,
        scope: Scope::Operate,
    })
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

    let missing = schema.execute(authorized_request("command-default")).await;
    assert_code(&missing, "INVALID_EXECUTION");
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 1);
    assert_eq!(seen.native_command_admissions.load(Ordering::SeqCst), 0);
    assert!(seen.ordinary_sessions.lock().unwrap().is_empty());

    let registry = root.0.join("app/containers.toml");
    fs::write(&registry, "default='fixture'\n[profiles.fixture]\nruntime='apple-container'\nimage='fixture:local'\nrunnerPath='/opt/noko-fixture/container'\n").unwrap();
    fs::set_permissions(&registry, fs::Permissions::from_mode(0o600)).unwrap();

    // Apple Container is rejected by the production launcher before spawning.
    // This covers real admission and fail-closed execution, not engine success.
    for name in [
        "command-selectorless",
        "command-default",
        "container-selectorless",
        "container-default",
    ] {
        let response = schema.execute(authorized_request(name)).await;
        assert_code(&response, "EXECUTION_FAILED");
        let id = seen
            .ordinary_sessions
            .lock()
            .unwrap()
            .pop()
            .expect("base monitored step ran");
        let (_, snapshot) = store
            .load_owned_snapshot(&id, "fixture-owner")
            .unwrap()
            .unwrap();
        assert_eq!(snapshot.status, SessionStatus::Failed);
        assert_eq!(snapshot.executions.len(), 2);
        assert_eq!(snapshot.executions[0].status, ExecutionStatus::Completed);
        assert_eq!(
            snapshot.executions[0].accepted_output,
            Some(json!({"ordinary":true}))
        );
        assert_eq!(snapshot.executions[1].status, ExecutionStatus::Failed);
        assert_eq!(
            snapshot.executions[1].failure_reason.as_deref(),
            Some("adapter: container execution failed")
        );
    }
    assert_eq!(seen.native_inputs.load(Ordering::SeqCst), 5);
    assert_eq!(seen.native_command_admissions.load(Ordering::SeqCst), 4);
    assert_eq!(seen.subprocesses.load(Ordering::SeqCst), 0);
    assert_eq!(seen.fallback_launches.load(Ordering::SeqCst), 0);
}
