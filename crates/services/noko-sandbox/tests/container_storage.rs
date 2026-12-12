#![forbid(unsafe_code)]

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use noko_sandbox::{
    ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection, ContainerTarget,
    DefaultContainerOverrides, ResolvedContainer,
    container_storage::{ContainerStoragePolicy, StorageVolumes, ensure_capacity, report},
};
use std::{future::Future, path::Path, pin::Pin, sync::Mutex};
use tokio_util::sync::CancellationToken;

struct Volumes(u64);
impl StorageVolumes for Volumes {
    fn available_bytes(&self, _: &Path) -> Result<u64, String> {
        Ok(self.0)
    }
}
#[derive(Default)]
struct Fake(Mutex<Vec<Vec<String>>>);
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        assert!(spec.deadline.is_some());
        self.0.lock().unwrap().push(spec.args.clone());
        Box::pin(async move {
            Ok(RunResult {
                stdout: if spec.args.ends_with(&["--help".into()]) {
                    b"--keep-storage".to_vec()
                } else {
                    b"{}".to_vec()
                },
                ..Default::default()
            })
        })
    }
}
fn target(runtime: ContainerRuntime) -> ResolvedContainer {
    let mut inventory = ContainerInventory::default();
    inventory
        .register(runtime, "/opt/runtime".into(), vec!["image".into()])
        .unwrap();
    ContainerRegistry::parse_toml("")
        .unwrap()
        .resolve(
            &ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime,
                image: Some("image".into()),
                runner_path: None,
            }),
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap()
}
#[tokio::test]
async fn container_storage_absent_and_low() {
    let policy = ContainerStoragePolicy {
        minimum_free_mib: Some(1),
        ..Default::default()
    };
    let result = report(
        None,
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &policy,
        false,
        None,
        &Fake::default(),
        &Volumes(10),
        CancellationToken::new(),
    )
    .await;
    assert_eq!(result.status, "low");
    assert_eq!(result.diagnostics, ["no container runtime found"]);
    assert!(
        ensure_capacity(&result, "container run")
            .unwrap_err()
            .to_string()
            .contains("was not started")
    );
}
#[tokio::test]
async fn container_storage_podman_support_is_probed_before_prune() {
    let runtime = target(ContainerRuntime::Podman);
    let runner = Fake::default();
    let result = report(
        Some(&runtime),
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &ContainerStoragePolicy::default(),
        true,
        Some(4),
        &runner,
        &Volumes(100),
        CancellationToken::new(),
    )
    .await;
    assert!(result.usage.is_some());
    assert!(result.reclaim.is_some());
    let calls = runner.0.lock().unwrap();
    assert_eq!(calls.len(), 3);
    assert_eq!(calls[1], ["builder", "prune", "--help"]);
    assert_eq!(
        calls[2],
        ["builder", "prune", "--force", "--keep-storage", "4MiB"]
    );
}

struct Timeout;
impl ProcessRunner for Timeout {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        assert!(spec.deadline.is_some());
        Box::pin(async { Err(ProcrunError::Timeout) })
    }
}
#[tokio::test]
async fn container_storage_timeout_is_diagnostic() {
    let rt = target(ContainerRuntime::Docker);
    let result = report(
        Some(&rt),
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &ContainerStoragePolicy::default(),
        false,
        None,
        &Timeout,
        &Volumes(100),
        CancellationToken::new(),
    )
    .await;
    assert!(result.diagnostics.iter().any(|d| d.contains("timed out")));
}

#[cfg(target_os = "macos")]
mod apple {
    use super::*;
    use noko_procrun::SystemProcessRunner;
    use noko_sandbox::{AppleCliConfig, AppleContainerAdmission, MountStagingCustody};
    use std::os::unix::fs::PermissionsExt;

    struct AppleFake(Mutex<Vec<Vec<String>>>);
    impl ProcessRunner for AppleFake {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            assert!(spec.deadline.is_some());
            self.0.lock().unwrap().push(spec.args.clone());
            Box::pin(async move {
                let stdout = match spec.args[0].as_str() {
                    "--version" => b"container CLI version 1.6.1 (build: release)".to_vec(),
                    "builder" => br#"[{"status":"running"}]"#.to_vec(),
                    _ => b"{}".to_vec(),
                };
                Ok(RunResult {
                    stdout,
                    ..Default::default()
                })
            })
        }
    }
    async fn admission(
        path: &Path,
        root: &Path,
        runner: &dyn ProcessRunner,
    ) -> AppleContainerAdmission {
        let cli = AppleContainerAdmission::verify_cli(
            &AppleCliConfig {
                cli_path: path.into(),
                allowed_versions: vec!["1.6.1".into()],
                trust_admin_group: true,
            },
            runner,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let (custody, _) = MountStagingCustody::open(root, &cli, runner, CancellationToken::new())
            .await
            .unwrap();
        AppleContainerAdmission::new(cli, custody)
    }
    #[tokio::test]
    async fn container_storage_apple_fake_reclaims_with_admission() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::create_dir(root.join("libexec")).unwrap();
        std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
        std::fs::copy("/usr/bin/true", root.join("libexec/container")).unwrap();
        let app = root.join("app");
        std::fs::create_dir(&app).unwrap();
        std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
        let runner = AppleFake(Mutex::new(Vec::new()));
        let admission = admission(&root.join("libexec/container"), &app, &runner).await;
        let rt = target(ContainerRuntime::AppleContainer);
        let result = report(
            Some(&rt),
            Some(&admission),
            &root,
            &root,
            &ContainerStoragePolicy::default(),
            true,
            Some(4),
            &runner,
            &Volumes(100),
            CancellationToken::new(),
        )
        .await;
        assert_eq!(result.builder, Some("running"));
        assert!(result.reclaim.is_some());
        let calls = runner.0.lock().unwrap();
        assert!(calls.iter().any(|c| c
            == &[
                "exec",
                "buildkit",
                "buildctl",
                "prune",
                "--all",
                "--keep-storage",
                "4MiB"
            ]));
        assert!(calls.iter().any(|c| c == &["clean", "buildkit"]));
    }
    #[tokio::test]
    async fn container_storage_live_apple() {
        if std::env::var("NOKO_LIVE_APPLE_CONTAINER").as_deref() != Ok("1") {
            return;
        }
        let path = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .map(|p| p.join("container"))
            .find(|p| p.is_file())
            .unwrap()
            .canonicalize()
            .unwrap();
        let cli = path
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("libexec/container");
        let home = std::path::PathBuf::from(std::env::var_os("HOME").unwrap());
        let app = tempfile::tempdir_in(&home).unwrap();
        let runner = SystemProcessRunner;
        let admission = admission(&cli, app.path(), &runner).await;
        let rt = target(ContainerRuntime::AppleContainer);
        let result = report(
            Some(&rt),
            Some(&admission),
            &home,
            &home.join("Library/Application Support/com.apple.container"),
            &ContainerStoragePolicy::default(),
            false,
            None,
            &runner,
            &noko_sandbox::container_storage::SystemStorageVolumes,
            CancellationToken::new(),
        )
        .await;
        assert!(result.usage.is_some(), "{:?}", result.diagnostics);
        assert!(
            matches!(result.builder, Some("running" | "stopped" | "absent")),
            "{:?}",
            result.diagnostics
        );
    }
}

struct ChangingVolumes(std::sync::atomic::AtomicUsize);
impl StorageVolumes for ChangingVolumes {
    fn available_bytes(&self, _: &Path) -> Result<u64, String> {
        let call = self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Ok(if call < 2 { 1 } else { 2 * 1024 * 1024 })
    }
}
#[tokio::test]
async fn container_storage_rechecks_capacity_after_reclaim() {
    let rt = target(ContainerRuntime::Podman);
    let policy = ContainerStoragePolicy {
        minimum_free_mib: Some(1),
        ..Default::default()
    };
    let result = report(
        Some(&rt),
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &policy,
        true,
        Some(1),
        &Fake::default(),
        &ChangingVolumes(std::sync::atomic::AtomicUsize::new(0)),
        CancellationToken::new(),
    )
    .await;
    assert_eq!(result.status, "ok");
    assert!(ensure_capacity(&result, "build").is_ok());
}

#[tokio::test]
async fn container_storage_gate_only_prunes_when_low() {
    use noko_sandbox::container_storage::ensure_capacity_for_target;
    let rt = target(ContainerRuntime::Podman);
    let policy = ContainerStoragePolicy {
        minimum_free_mib: Some(1),
        build_cache_budget_mib: Some(4),
        ..Default::default()
    };
    let runner = Fake::default();
    ensure_capacity_for_target(
        &rt,
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &policy,
        "container run",
        &runner,
        &Volumes(2 * 1024 * 1024),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(
        !runner
            .0
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.iter().any(|a| a == "prune"))
    );
    let failure = ensure_capacity_for_target(
        &rt,
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &policy,
        "container run",
        &runner,
        &Volumes(1),
        CancellationToken::new(),
    )
    .await
    .unwrap_err();
    assert_eq!(
        failure.to_string(),
        "insufficient_disk_space: container run was not started"
    );
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.iter().any(|a| a == "prune"))
    );
}

struct UnsupportedPrune(Mutex<Vec<Vec<String>>>);
impl ProcessRunner for UnsupportedPrune {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        self.0.lock().unwrap().push(spec.args);
        Box::pin(async {
            Ok(RunResult {
                stdout: b"{}".to_vec(),
                ..Default::default()
            })
        })
    }
}
#[tokio::test]
async fn container_storage_unsupported_reclaim_never_prunes() {
    let rt = target(ContainerRuntime::Docker);
    let runner = UnsupportedPrune(Mutex::new(Vec::new()));
    let result = report(
        Some(&rt),
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &ContainerStoragePolicy::default(),
        true,
        Some(4),
        &runner,
        &Volumes(10),
        CancellationToken::new(),
    )
    .await;
    assert!(
        result
            .diagnostics
            .iter()
            .any(|d| d == "reclaim is unsupported for this runtime")
    );
    assert_eq!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .filter(|args| args.first().is_some_and(|a| a == "builder"))
            .count(),
        1
    );
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .all(|args| !args.iter().any(|a| a == "--force"))
    );
}

#[tokio::test]
async fn container_storage_reclaim_without_keep_never_prunes() {
    let rt = target(ContainerRuntime::Podman);
    let runner = Fake::default();
    let result = report(
        Some(&rt),
        None,
        Path::new("/work"),
        Path::new("/engine"),
        &ContainerStoragePolicy::default(),
        true,
        None,
        &runner,
        &Volumes(100),
        CancellationToken::new(),
    )
    .await;
    assert!(result.reclaim.is_none());
    assert!(
        result.diagnostics.iter().any(|d| d
            == "reclaim skipped: set --keep-storage-mib, [container_storage] build_cache_budget_mib, or NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB")
    );
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .all(|args| !args.iter().any(|arg| arg == "prune"))
    );
}
