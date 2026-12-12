use std::{collections::HashMap, future::Future, pin::Pin};

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_sandbox::{
    ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile,
    SandboxPolicy, run_workflow_container_admitted,
};
use tokio_util::sync::CancellationToken;

struct NoSpawn;

impl ProcessRunner for NoSpawn {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        panic!("an unadmitted Apple container must never launch a process")
    }
}
async fn assert_blocked(runner: &dyn ProcessRunner, cli: &std::path::Path) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: root,
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::new(),
    };
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            cli.to_path_buf(),
            ["synthetic:local".into()],
        )
        .unwrap();
    let registry = ContainerRegistry::parse_toml(&format!(
        "[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath='{}'\n",
        cli.display()
    ))
    .unwrap();
    let env = DefaultContainerOverrides {
        profile: Some("fixture".into()),
        ..Default::default()
    };
    let sandbox = serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
    let decision = registry
        .resolve_workflow_sandbox(&sandbox, &env, &inventory)
        .unwrap()
        .unwrap();
    let error = run_workflow_container_admitted(
        &decision,
        &policy,
        &host,
        ContainerLimits::default(),
        CommandSpec::new("/bin/true"),
        runner,
        CancellationToken::new(),
        None,
    )
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert!(
        error
            .to_string()
            .contains("Apple Container is not admitted on this host")
    );
}
#[tokio::test]
async fn apple_blocked_without_admission() {
    assert_blocked(&NoSpawn, std::path::Path::new("/usr/bin/true")).await;
}
#[test]
fn apple_blocked_on_linux_cfg() {
    use noko_sandbox::{HostOs, container_runtime_admitted as admitted};
    assert!(!admitted(
        ContainerRuntime::AppleContainer,
        HostOs::Linux,
        true
    ));
    assert!(!admitted(
        ContainerRuntime::AppleContainer,
        HostOs::Other,
        true
    ));
    assert!(!admitted(
        ContainerRuntime::AppleContainer,
        HostOs::Macos,
        false
    ));
    assert!(admitted(
        ContainerRuntime::AppleContainer,
        HostOs::Macos,
        true
    ));
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
        assert!(admitted(runtime, HostOs::Linux, false));
        assert!(!admitted(runtime, HostOs::Macos, true));
        assert!(!admitted(runtime, HostOs::Other, true));
    }
}
#[test]
fn mountless_route_admits_docker_on_macos_and_linux_only_without_mounts_or_ipc() {
    use noko_sandbox::{HostOs, mountless_route_admitted as admitted};
    assert!(admitted(ContainerRuntime::Docker, HostOs::Macos, 0, false));
    assert!(admitted(ContainerRuntime::Docker, HostOs::Linux, 0, false));
    assert!(admitted(ContainerRuntime::Podman, HostOs::Linux, 0, false));
    assert!(!admitted(ContainerRuntime::Podman, HostOs::Macos, 0, false));
    assert!(!admitted(ContainerRuntime::Docker, HostOs::Other, 0, false));
    for os in [HostOs::Macos, HostOs::Linux, HostOs::Other] {
        assert!(!admitted(ContainerRuntime::AppleContainer, os, 0, false));
        assert!(!admitted(ContainerRuntime::Docker, os, 1, false));
        assert!(!admitted(ContainerRuntime::Docker, os, 0, true));
    }
}
#[cfg(target_os = "macos")]
#[derive(Default)]
struct RecordingRunner(std::sync::Mutex<Vec<CommandSpec>>, Option<Vec<u8>>);
#[cfg(target_os = "macos")]
impl ProcessRunner for RecordingRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(spec);
            Ok(RunResult {
                stdout: self.1.clone().unwrap_or_else(|| {
                    b"container CLI version 9.9.9 (build: release, commit: x)\n".to_vec()
                }),
                stderr: Vec::new(),
                exit_code: 0,
                signaled: false,
                stdout_retained_bytes: 24,
                stdout_invalid_utf8: false,
                truncated: false,
                survivors: 0,
            })
        })
    }
}
#[cfg(target_os = "macos")]
fn cli_fixture(mode: u32) -> (tempfile::TempDir, std::path::PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let libexec = dir.path().canonicalize().unwrap().join("libexec");
    std::fs::create_dir(&libexec).unwrap();
    std::fs::create_dir(libexec.join("container-plugins")).unwrap();
    let path = libexec.join("container");
    std::fs::copy("/usr/bin/true", &path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
    (dir, path)
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn admission_rejects_writable_cli() {
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path) = cli_fixture(0o775);
    let runner = RecordingRunner::default();
    for mode in [0o775, 0o757] {
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
        assert!(
            noko_sandbox::AppleContainerAdmission::verify_cli(
                &noko_sandbox::AppleCliConfig {
                    cli_path: path.clone(),
                    allowed_versions: vec!["9.9.9".into()],
                    trust_admin_group: true
                },
                &runner,
                CancellationToken::new()
            )
            .await
            .is_err()
        );
    }
    assert!(runner.0.lock().unwrap().is_empty());
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn admission_rejects_unlisted_version() {
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner::default();
    assert!(
        noko_sandbox::AppleContainerAdmission::verify_cli(
            &noko_sandbox::AppleCliConfig {
                cli_path: path.clone(),
                allowed_versions: vec!["1.0".into()],
                trust_admin_group: true
            },
            &runner,
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    {
        let calls = runner.0.lock().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].args, ["--version"]);
    }
    for output in [
        "container CLI version 9.9 (build: release)\n",
        "container CLI version 9.9.9 (build: release)\nextra\n",
        "container version 9.9.9\n",
    ] {
        let runner = RecordingRunner(
            std::sync::Mutex::new(Vec::new()),
            Some(output.as_bytes().to_vec()),
        );
        let config = noko_sandbox::AppleCliConfig {
            cli_path: path.clone(),
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: true,
        };
        assert!(
            noko_sandbox::AppleContainerAdmission::verify_cli(
                &config,
                &runner,
                CancellationToken::new()
            )
            .await
            .is_err()
        );
        assert_eq!(runner.0.lock().unwrap().len(), 1);
    }
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn verified_cli_alone_does_not_admit() {
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner::default();
    let _verified = noko_sandbox::AppleContainerAdmission::verify_cli(
        &noko_sandbox::AppleCliConfig {
            cli_path: path.clone(),
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: true,
        },
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    // Verification alone grants no staging custody or launch authority.
    assert_blocked(&runner, &path).await;
    let calls = runner.0.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].path, path);
    assert_eq!(calls[0].args, ["--version"]);
}
#[cfg(not(target_os = "macos"))]
#[tokio::test]
async fn apple_unavailable_on_other_hosts() {
    assert_blocked(&NoSpawn, std::path::Path::new("/usr/bin/true")).await;
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn admission_rejects_writable_parent() {
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path) = cli_fixture(0o755);
    let parent = path.parent().unwrap();
    let runner = RecordingRunner::default();
    for mode in [0o777, 0o775] {
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(mode)).unwrap();
        let config = noko_sandbox::AppleCliConfig {
            cli_path: path.clone(),
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: false,
        };
        assert!(
            noko_sandbox::AppleContainerAdmission::verify_cli(
                &config,
                &runner,
                CancellationToken::new()
            )
            .await
            .is_err()
        );
    }
    assert!(runner.0.lock().unwrap().is_empty());
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn admission_rejects_script_cli() {
    let (_dir, path) = cli_fixture(0o755);
    std::fs::write(&path, b"#!/bin/sh\nexit 0\n").unwrap();
    let runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path,
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    assert!(
        noko_sandbox::AppleContainerAdmission::verify_cli(
            &config,
            &runner,
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert!(runner.0.lock().unwrap().is_empty());
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn admission_accepts_real_version_format() {
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner(
        std::sync::Mutex::new(Vec::new()),
        Some(b"container CLI version 1.6.1 (build: release, commit: unspeci)\n".to_vec()),
    );
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path.clone(),
        allowed_versions: vec!["1.6.1".into()],
        trust_admin_group: true,
    };
    assert!(
        noko_sandbox::AppleContainerAdmission::verify_cli(
            &config,
            &runner,
            CancellationToken::new()
        )
        .await
        .is_ok()
    );
    let calls = runner.0.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].path, path);
    assert_eq!(calls[0].args, ["--version"]);
    assert!(!calls[0].inherit_env);
    assert_eq!(
        calls[0].env,
        [(
            "CONTAINER_INSTALL_ROOT".to_owned(),
            path.parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_str()
                .unwrap()
                .to_owned()
        )]
    );
    assert_eq!(calls[0].output_limit, Some(4096));
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn custody_layout_private_and_no_follow() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path,
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
        &config,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = tempfile::tempdir().unwrap();
    let (custody, report) = noko_sandbox::MountStagingCustody::open(
        app.path().canonicalize().unwrap().as_path(),
        &cli,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(report.retained, 0);
    for child in ["", "records", "stages"] {
        let p = app.path().join("sandbox/apple-custody").join(child);
        assert_eq!(
            std::fs::metadata(p).unwrap().permissions().mode() & 0o7777,
            0o700
        );
    }
    drop(custody);
    let other = tempfile::tempdir().unwrap();
    let sandbox = other.path().join("sandbox");
    std::fs::create_dir(&sandbox).unwrap();
    std::fs::set_permissions(&sandbox, std::fs::Permissions::from_mode(0o700)).unwrap();
    symlink(
        app.path().join("sandbox/apple-custody"),
        sandbox.join("apple-custody"),
    )
    .unwrap();
    assert!(
        noko_sandbox::MountStagingCustody::open(
            other.path().canonicalize().unwrap().as_path(),
            &cli,
            &runner,
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    std::fs::remove_file(sandbox.join("apple-custody")).unwrap();
    std::fs::create_dir(sandbox.join("apple-custody")).unwrap();
    std::fs::set_permissions(
        sandbox.join("apple-custody"),
        std::fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    assert!(
        noko_sandbox::MountStagingCustody::open(
            other.path().canonicalize().unwrap().as_path(),
            &cli,
            &runner,
            CancellationToken::new()
        )
        .await
        .is_err()
    );
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn custody_recovers_orphan_attempt() {
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path.clone(),
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
        &config,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = tempfile::tempdir().unwrap();
    let root = app.path().canonicalize().unwrap();
    let (custody, _) =
        noko_sandbox::MountStagingCustody::open(&root, &cli, &runner, CancellationToken::new())
            .await
            .unwrap();
    drop(custody);
    let attempt = "0123456789abcdef0123456789abcdef";
    let dir = root.join("sandbox/apple-custody");
    std::fs::create_dir(dir.join("stages").join(attempt)).unwrap();
    let hash = Sha256::digest(std::fs::read(&path).unwrap());
    let hash = hash.iter().map(|b| format!("{b:02x}")).collect::<String>();
    let record = serde_json::json!({"version":1,"attempt":attempt,"container_name":format!("noko-{attempt}"),"cli_sha256":hash,"entries":[],"state":"launching"});
    let path = dir.join("records").join(format!("{attempt}.json"));
    std::fs::write(&path, serde_json::to_vec(&record).unwrap()).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let (_custody, report) =
        noko_sandbox::MountStagingCustody::open(&root, &cli, &runner, CancellationToken::new())
            .await
            .unwrap();
    assert_eq!(report.retired, 1);
    assert!(!path.exists());
    assert!(!dir.join("stages").join(attempt).exists());
    let calls = runner.0.lock().unwrap();
    assert_eq!(
        calls[1].args,
        ["delete", "--force", &format!("noko-{attempt}")]
    );
    assert_eq!(calls[2].args, ["list", "--all", "--quiet"]);
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn custody_retains_unverified_orphan() {
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path) = cli_fixture(0o755);
    let version_runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path.clone(),
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
        &config,
        &version_runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = tempfile::tempdir().unwrap();
    let root = app.path().canonicalize().unwrap();
    let (custody, _) = noko_sandbox::MountStagingCustody::open(
        &root,
        &cli,
        &version_runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    drop(custody);
    let attempt = "0123456789abcdef0123456789abcdef";
    let name = format!("noko-{attempt}");
    let dir = root.join("sandbox/apple-custody");
    std::fs::create_dir(dir.join("stages").join(attempt)).unwrap();
    let hash = Sha256::digest(std::fs::read(&path).unwrap())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let record = serde_json::json!({"version":1,"attempt":attempt,"container_name":name,"cli_sha256":hash,"entries":[],"state":"launching"});
    let record_path = dir.join("records").join(format!("{attempt}.json"));
    std::fs::write(&record_path, serde_json::to_vec(&record).unwrap()).unwrap();
    std::fs::set_permissions(&record_path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let runner = RecordingRunner(
        std::sync::Mutex::new(Vec::new()),
        Some(format!("{name}\n").into_bytes()),
    );
    let (_custody, report) =
        noko_sandbox::MountStagingCustody::open(&root, &cli, &runner, CancellationToken::new())
            .await
            .unwrap();
    assert_eq!(report.retained, 1);
    assert!(record_path.exists());
    assert!(dir.join("stages").join(attempt).exists());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn launch_rebinds_cli_identity() {
    use std::os::unix::fs::PermissionsExt;
    let (_dir, path) = cli_fixture(0o755);
    let runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path.clone(),
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
        &config,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = tempfile::tempdir().unwrap();
    let root = app.path().canonicalize().unwrap();
    let app_root = root.join("app");
    let owner_home = root.join("owner");
    let state_dir = root.join("state");
    let work = root.join("work");
    for dir in [&app_root, &owner_home, &state_dir, &work] {
        std::fs::create_dir(dir).unwrap();
    }
    for name in ["home", "tmp"] {
        std::fs::create_dir(state_dir.join(name)).unwrap();
    }
    let (custody, _) =
        noko_sandbox::MountStagingCustody::open(&app_root, &cli, &runner, CancellationToken::new())
            .await
            .unwrap();
    let admission = noko_sandbox::AppleContainerAdmission::new(cli, custody);
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            path.clone(),
            ["synthetic:local".into()],
        )
        .unwrap();
    let registry = ContainerRegistry::parse_toml(&format!(
        "[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath='{}'\n",
        path.display()
    ))
    .unwrap();
    let env = DefaultContainerOverrides {
        profile: Some("fixture".into()),
        ..Default::default()
    };
    let sandbox = serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
    let decision = registry
        .resolve_workflow_sandbox(&sandbox, &env, &inventory)
        .unwrap()
        .unwrap();
    let host = HostPaths {
        app_root,
        owner_home,
        state_dir,
    };
    let policy = SandboxPolicy {
        backend: SandboxBackend::Container,
        ipc: SandboxIpcProfile::GeneralCommand,
        network: NetworkPolicy::Denied,
        working_dir: work,
        read_paths: vec![],
        write_paths: vec![],
        deny_write_paths: Vec::new(),
        credential_paths: vec![],
        environment: HashMap::new(),
    };
    std::fs::remove_file(&path).unwrap();
    std::fs::copy("/usr/bin/true", &path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let error = run_workflow_container_admitted(
        &decision,
        &policy,
        &host,
        ContainerLimits::default(),
        CommandSpec::new("/bin/true"),
        &runner,
        CancellationToken::new(),
        Some(&admission),
    )
    .await
    .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert!(
        error
            .to_string()
            .contains("Apple Container CLI changed since admission")
    );
    assert_eq!(runner.0.lock().unwrap().len(), 1);
}

#[cfg(target_os = "macos")]
pub(crate) struct AdmittedFixture {
    _cli_dir: tempfile::TempDir,
    pub(crate) _temp: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
    pub(crate) admission: noko_sandbox::AppleContainerAdmission,
    decision: noko_sandbox::WorkflowContainer<'static>,
}

#[cfg(target_os = "macos")]
impl AdmittedFixture {
    pub(crate) async fn new() -> Self {
        let (cli_dir, cli_path) = cli_fixture(0o755);
        let version_runner = RecordingRunner::default();
        let config = noko_sandbox::AppleCliConfig {
            cli_path: cli_path.clone(),
            allowed_versions: vec!["9.9.9".into()],
            trust_admin_group: true,
        };
        let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
            &config,
            &version_runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        // Keep the required plugin socket below macOS's SUN_LEN limit even
        // when the test runner supplies the canonical project TMPDIR.
        let temp = tempfile::Builder::new()
            .prefix("")
            .rand_bytes(1)
            .tempdir()
            .unwrap();
        let root = temp.path().canonicalize().unwrap();
        let host = HostPaths {
            app_root: root.clone(),
            owner_home: root.join("owner"),
            state_dir: root.join("state"),
        };
        let work = root.join("work");
        for dir in [&host.owner_home, &host.state_dir, &work] {
            std::fs::create_dir(dir).unwrap();
        }
        for name in ["home", "tmp"] {
            std::fs::create_dir(host.state_dir.join(name)).unwrap();
        }
        std::fs::create_dir_all(work.join(".noko/plugins")).unwrap();
        let (custody, _) = noko_sandbox::MountStagingCustody::open(
            &host.app_root,
            &cli,
            &version_runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let admission = noko_sandbox::AppleContainerAdmission::new(cli, custody);
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::AppleContainer,
                cli_path.clone(),
                ["synthetic:local".into()],
            )
            .unwrap();
        let registry = ContainerRegistry::parse_toml(&format!("[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath='{}'\n", cli_path.display())).unwrap();
        let env = DefaultContainerOverrides {
            profile: Some("fixture".into()),
            ..Default::default()
        };
        let sandbox = serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
        let resolved = match registry
            .resolve_workflow_sandbox(&sandbox, &env, &inventory)
            .unwrap()
            .unwrap()
        {
            noko_sandbox::WorkflowContainer::Resolved(value) => value,
            _ => panic!("expected resolved container"),
        };
        let policy = SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: work,
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: Vec::new(),
            credential_paths: vec![],
            environment: HashMap::new(),
        };
        Self {
            _cli_dir: cli_dir,
            _temp: temp,
            host,
            policy,
            admission,
            decision: noko_sandbox::WorkflowContainer::Resolved(resolved),
        }
    }
    pub(crate) async fn launch(&self, runner: &dyn ProcessRunner) -> noko_sandbox::OciRunError {
        run_workflow_container_admitted(
            &self.decision,
            &self.policy,
            &self.host,
            ContainerLimits::default(),
            CommandSpec::new("/bin/true"),
            runner,
            CancellationToken::new(),
            Some(&self.admission),
        )
        .await
        .unwrap_err()
    }
}

#[cfg(target_os = "macos")]
fn preflight_runner() -> RecordingRunner {
    RecordingRunner(
        std::sync::Mutex::new(Vec::new()),
        Some(include_bytes!("fixtures/apple/image-inspect.json").to_vec()),
    )
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn apple_d24_plugin_roots_never_mounted() {
    for selector in 0..3 {
        let mut fixture = AdmittedFixture::new().await;
        let forbidden = match selector {
            0 => fixture.host.app_root.join("plugins"),
            1 => fixture.host.owner_home.join(".noko/plugins"),
            _ => fixture.policy.working_dir.join(".noko/plugins"),
        };
        std::fs::create_dir_all(&forbidden).unwrap();
        fixture.policy.read_paths.push(forbidden);
        let runner = preflight_runner();
        let error = fixture.launch(&runner).await;
        assert_eq!(error.exit_code(), 125);
        assert!(error.to_string().contains("overlaps plugin storage"));
        let calls = runner.0.lock().unwrap();
        assert!(
            calls
                .iter()
                .all(|call| call.args.first().is_none_or(|arg| arg != "run"))
        );
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn apple_plugin_ipc_blocked() {
    let mut fixture = AdmittedFixture::new().await;
    let dir = fixture.host.app_root.join("plugin");
    std::fs::create_dir(&dir).unwrap();
    let _socket = std::os::unix::net::UnixListener::bind(dir.join("plugin-api.sock")).unwrap();
    fixture.policy.ipc = SandboxIpcProfile::PluginIpc;
    let runner = preflight_runner();
    let error = fixture.launch(&runner).await;
    assert_eq!(error.exit_code(), 125);
    assert!(
        error
            .to_string()
            .contains("plugin IPC unavailable in Apple Container")
    );
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .all(|call| call.args.first().is_none_or(|arg| arg != "run"))
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn apple_preflight_failure_has_no_host_fallback() {
    struct FailureRunner(std::sync::Mutex<Vec<CommandSpec>>);
    impl ProcessRunner for FailureRunner {
        fn run<'a>(
            &'a self,
            command: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                self.0.lock().unwrap().push(command);
                Ok(RunResult {
                    exit_code: 1,
                    ..RunResult::default()
                })
            })
        }
    }
    let fixture = AdmittedFixture::new().await;
    let runner = FailureRunner(std::sync::Mutex::new(Vec::new()));
    let error = fixture.launch(&runner).await;
    assert_eq!(error.exit_code(), 125);
    assert!(
        error
            .to_string()
            .contains("Apple Container services are not running")
    );
    let calls = runner.0.lock().unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].path, fixture.admission.cli_path());
    assert_eq!(calls[0].args, ["list", "--all", "--quiet"]);
}

#[cfg(target_os = "macos")]
#[path = "fixtures/apple/run_path.rs"]
mod run_path;

#[cfg(target_os = "macos")]
#[tokio::test]
async fn no_host_fallback_on_apple_failure() {
    run_path::assert_no_host_fallback_on_apple_failure().await;
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn custody_recovers_with_large_container_list() {
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::PermissionsExt;
    struct LargeList;
    impl ProcessRunner for LargeList {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let output = if spec.args.first().is_some_and(|arg| arg == "list") {
                    "unrelated-container\n".repeat(300).into_bytes()
                } else {
                    Vec::new()
                };
                let truncated = output.len() as u64 > spec.output_limit.unwrap_or(u64::MAX);
                Ok(RunResult {
                    stdout: output,
                    truncated,
                    ..RunResult::default()
                })
            })
        }
    }
    let (_dir, path) = cli_fixture(0o755);
    let version_runner = RecordingRunner::default();
    let config = noko_sandbox::AppleCliConfig {
        cli_path: path.clone(),
        allowed_versions: vec!["9.9.9".into()],
        trust_admin_group: true,
    };
    let cli = noko_sandbox::AppleContainerAdmission::verify_cli(
        &config,
        &version_runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = tempfile::tempdir().unwrap();
    let root = app.path().canonicalize().unwrap();
    let (custody, _) = noko_sandbox::MountStagingCustody::open(
        &root,
        &cli,
        &version_runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    drop(custody);
    let attempt = "0123456789abcdef0123456789abcdef";
    let dir = root.join("sandbox/apple-custody");
    std::fs::create_dir(dir.join("stages").join(attempt)).unwrap();
    let hash = Sha256::digest(std::fs::read(&path).unwrap())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let record = serde_json::json!({"version":1,"attempt":attempt,"container_name":format!("noko-{attempt}"),"cli_sha256":hash,"entries":[],"state":"launching"});
    let record_path = dir.join("records").join(format!("{attempt}.json"));
    std::fs::write(&record_path, serde_json::to_vec(&record).unwrap()).unwrap();
    std::fs::set_permissions(&record_path, std::fs::Permissions::from_mode(0o600)).unwrap();
    let (_custody, report) =
        noko_sandbox::MountStagingCustody::open(&root, &cli, &LargeList, CancellationToken::new())
            .await
            .unwrap();
    assert_eq!(report.retired, 1);
    assert!(!record_path.exists());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn projection_drift_at_container_exit_is_rejected() {
    use noko_sandbox::plugin_projection::{PluginExecutable, PluginProjectionPolicy};
    use std::{collections::BTreeSet, os::unix::fs::PermissionsExt, path::Path};
    struct ExitDrift {
        source: std::path::PathBuf,
        name: std::sync::Mutex<String>,
    }
    impl ProcessRunner for ExitDrift {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let mut output = RunResult::default();
                match spec.args.first().map(String::as_str) {
                    Some("image") => {
                        output.stdout = include_bytes!("fixtures/apple/image-inspect.json").to_vec()
                    }
                    Some("run") => {
                        *self.name.lock().unwrap() = spec.args[2].clone();
                        std::fs::write(&self.source, b"changed executable").unwrap();
                    }
                    Some("inspect") => {
                        output.stdout = serde_json::to_vec(
                            &serde_json::json!([{ "id": *self.name.lock().unwrap() }]),
                        )
                        .unwrap()
                    }
                    _ => {}
                }
                Ok(output)
            })
        }
    }
    let mut fixture = AdmittedFixture::new().await;
    let source = fixture._temp.path().join("noko-projected");
    std::fs::write(&source, b"original executable").unwrap();
    std::fs::set_permissions(&source, std::fs::Permissions::from_mode(0o755)).unwrap();
    let names = BTreeSet::from(["noko-projected".to_owned()]);
    let policy = PluginProjectionPolicy {
        environment_allow: names.clone(),
        node_allow: names,
        environment_deny: BTreeSet::new(),
        node_deny: BTreeSet::new(),
        max_tier: 1,
    };
    fixture.admission = fixture
        .admission
        .with_plugin_projection(
            &policy,
            &[PluginExecutable {
                name: "noko-projected".into(),
                path: source.clone(),
                tier: 1,
            }],
            Path::new("/noko-plugin-bin"),
        )
        .unwrap();
    let error = fixture
        .launch(&ExitDrift {
            source,
            name: std::sync::Mutex::new(String::new()),
        })
        .await;
    assert_eq!(error.exit_code(), 125);
    assert!(
        error
            .to_string()
            .contains("execution could not be verified")
    );
}
