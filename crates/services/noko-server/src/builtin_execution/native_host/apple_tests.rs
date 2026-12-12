#![forbid(unsafe_code)]

use super::*;
use noko_adapter::NativeLifecycle;
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_sandbox::{AppleCliConfig, AppleContainerAdmission, MountStagingCustody};
use std::{future::Future, os::unix::fs::PermissionsExt, pin::Pin, time::Duration};
use tokio_util::sync::CancellationToken;

struct Runner;
impl ProcessRunner for Runner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let mut result = RunResult::default();
            if spec.args.first().is_some_and(|arg| arg == "--version") {
                result.stdout =
                    b"container CLI version 9.9.9 (build: release, commit: x)\n".to_vec();
            }
            Ok(result)
        })
    }
}

#[tokio::test]
async fn apple_admission_checks_node_and_clones_authority() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let libexec = root.join("libexec");
    std::fs::create_dir(&libexec).unwrap();
    std::fs::create_dir(libexec.join("container-plugins")).unwrap();
    let cli_path = libexec.join("container");
    std::fs::copy("/usr/bin/true", &cli_path).unwrap();
    std::fs::set_permissions(&cli_path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let cli = AppleContainerAdmission::verify_cli(
        &AppleCliConfig {
            cli_path,
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: true,
        },
        &Runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    std::fs::create_dir(root.join("app")).unwrap();
    let (custody, _) =
        MountStagingCustody::open(&root.join("app"), &cli, &Runner, CancellationToken::new())
            .await
            .unwrap();
    let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
    let config = NativeHostConfig {
        command: Arc::new(|| CommandSpec::new("/bin/true")),
        policy: SandboxPolicy {
            backend: noko_sandbox::SandboxBackend::Container,
            ipc: noko_sandbox::SandboxIpcProfile::GeneralCommand,
            network: noko_sandbox::NetworkPolicy::Denied,
            working_dir: root.clone(),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: Default::default(),
        },
        host: HostPaths {
            app_root: root.join("app"),
            owner_home: root.clone(),
            state_dir: root.clone(),
        },
        container: None,
        container_limits: Default::default(),
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &root.join("pool"),
                1,
                Duration::from_secs(2),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        weight: 1,
        timeout: Duration::from_secs(2),
        runner: Arc::new(Runner),
        redactor: noko_redact::Redactor::new(),
        progress_event: Arc::new(|| noko_runner::dispatch::ObservedBackendEvent {
            kind: String::new(),
            is_heartbeat: false,
            backend_session_id: None,
            streamed_text_delta: None,
            payload: serde_json::Value::Null,
            observed_at: std::time::SystemTime::now().into(),
        }),
        lifecycle: Arc::new(NativeLifecycle::default()),
    };
    let known = NodeId::new("known").unwrap();
    let unknown = NodeId::new("unknown").unwrap();
    let host = ServerNativeHost::from_host_config(
        [(known.clone(), config)].into(),
        ContainerInventory::default(),
        DefaultContainerOverrides::default(),
    )
    .with_apple_admission(admission.clone());
    assert!(host.apple_admission(&unknown).is_err());
    assert!(Arc::ptr_eq(
        &admission,
        &host.apple_admission(&known).unwrap().unwrap()
    ));
}
