#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin, sync::Arc, time::Duration};

use noko_adapter::{NativeHostConfig, NativeLifecycle};
use noko_graphql::execution::NativeHost;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_redact::Redactor;
use noko_sandbox::{
    AdmissionPool, ContainerInventory, ContainerLimits, DefaultContainerOverrides, HostPaths,
    NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy,
};
use noko_server::builtin_execution::{NativeNodeKey, ServerNativeHost};
use noko_workflow::model::{NodeId, WorkflowId};
use tokio_util::sync::CancellationToken;

struct NeverRun;
impl ProcessRunner for NeverRun {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async { Err(ProcrunError::InvalidCommand("unexpected invocation".into())) })
    }
}

fn config(root: &std::path::Path, argument: &'static str) -> NativeHostConfig {
    NativeHostConfig {
        command: Arc::new(move || {
            let mut command = CommandSpec::new("/bin/echo");
            command.args.push(argument.into());
            command
        }),
        policy: SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: root.into(),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: vec![],
            credential_paths: vec![],
            environment: Default::default(),
        },
        host: HostPaths {
            app_root: root.into(),
            owner_home: root.into(),
            state_dir: root.into(),
        },
        container: None,
        container_limits: ContainerLimits::default(),
        pool: Arc::new(
            AdmissionPool::new(
                &root.join("pool"),
                1,
                Duration::from_secs(1),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        timeout: Duration::from_secs(1),
        runner: Arc::new(NeverRun),
        redactor: Redactor::new(),
        progress_event: Arc::new(|| unreachable!()),
        lifecycle: Arc::new(NativeLifecycle::default()),
    }
}

#[test]
fn native_workflow_keys_select_distinct_configs() {
    let dir = tempfile::tempdir().unwrap();
    let node = NodeId::new("same").unwrap();
    let first = WorkflowId::new("first").unwrap();
    let second = WorkflowId::new("second").unwrap();
    let nodes = [
        (
            NativeNodeKey {
                workflow: first.clone(),
                node: node.clone(),
            },
            config(dir.path(), "first"),
        ),
        (
            NativeNodeKey {
                workflow: second.clone(),
                node: node.clone(),
            },
            config(dir.path(), "second"),
        ),
    ]
    .into();
    let host = ServerNativeHost::from_qualified_host_config(
        nodes,
        ContainerInventory::default(),
        DefaultContainerOverrides::default(),
    );
    assert_eq!(
        (host
            .inputs_for_workflow(&first, &node)
            .unwrap()
            .config
            .command)()
        .args,
        ["first"]
    );
    assert_eq!(
        (host
            .inputs_for_workflow(&second, &node)
            .unwrap()
            .config
            .command)()
        .args,
        ["second"]
    );
    assert!(host.inputs(&node).is_err());
    #[cfg(target_os = "linux")]
    {
        use noko_sandbox::{
            ContainerRuntime,
            mount_broker::{EngineGeneration, HostEngineConfig},
        };
        use noko_server::builtin_execution::LinuxNodeBroker;
        let engine = Arc::new(
            HostEngineConfig::new(
                dir.path().join("engine.sock"),
                0,
                0,
                EngineGeneration::new("test").unwrap(),
            )
            .unwrap(),
        );
        let broker =
            LinuxNodeBroker::new(engine, ContainerRuntime::Docker, "/usr/bin/docker".into())
                .unwrap();
        assert!(host.with_linux_brokers([(node, broker)].into()).is_err());
    }
}

#[test]
fn native_unqualified_lookup_requires_explicit_legacy_opt_in() {
    let dir = tempfile::tempdir().unwrap();
    let node = NodeId::new("node").unwrap();
    let workflow = WorkflowId::new("workflow").unwrap();
    let make_host = || {
        ServerNativeHost::from_host_config(
            [(node.clone(), config(dir.path(), "legacy"))].into(),
            ContainerInventory::default(),
            DefaultContainerOverrides::default(),
        )
    };
    assert!(make_host().inputs_for_workflow(&workflow, &node).is_err());
    assert!(
        make_host()
            .with_legacy_unqualified_inputs()
            .inputs_for_workflow(&workflow, &node)
            .is_ok()
    );
}
