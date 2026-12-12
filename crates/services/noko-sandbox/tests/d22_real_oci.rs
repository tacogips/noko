#![forbid(unsafe_code)]
#![cfg(target_os = "linux")]

use std::{
    collections::HashMap,
    fs,
    future::Future,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    pin::Pin,
    sync::Mutex,
};

use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult, SystemProcessRunner};
use noko_sandbox::{
    ContainerError, ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
    DefaultContainerOverrides, HostPaths, NetworkPolicy, REGISTRY_FILE, SandboxBackend,
    SandboxIpcProfile, SandboxPolicy, WorkflowContainerError, run_workflow_container,
};
use noko_workflow::{instance::sandbox::Sandbox, model::execution::decode_container};
use serde_json::json;
use tokio_util::sync::CancellationToken;

// The wrapper records only the generated name; all processes use the real runner.
#[derive(Default)]
struct RecordingRunner {
    system: SystemProcessRunner,
    name: Mutex<Option<String>>,
}

impl ProcessRunner for RecordingRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        if let Some(name) = spec.args.iter().find_map(|arg| arg.strip_prefix("--name=")) {
            *self.name.lock().unwrap() = Some(name.to_owned());
        }
        Box::pin(async move {
            let result = self.system.run(spec, cancel).await;
            if let Ok(output) = &result
                && output.exit_code != 0
            {
                eprintln!(
                    "OCI client exit {}: {}",
                    output.exit_code,
                    String::from_utf8_lossy(&output.stderr)
                );
            }
            result
        })
    }
}

fn write_registry(app: &Path, docker: &Path, image_a: &str, image_b: &str, default: &str) {
    let text = format!(
        "default = '{default}'\n[profiles.a]\nruntime = 'docker'\nimage = '{image_a}'\nrunnerPath = '{}'\n[profiles.b]\nruntime = 'docker'\nimage = '{image_b}'\nrunnerPath = '{}'\n",
        docker.display(),
        docker.display()
    );
    let file = app.join(REGISTRY_FILE);
    fs::write(&file, text).unwrap();
    fs::set_permissions(file, fs::Permissions::from_mode(0o600)).unwrap();
}

#[tokio::test]
#[ignore = "requires explicitly approved local synthetic images and a native Linux Docker engine"]
async fn d22_real_oci_selection_and_removal() {
    assert_eq!(std::env::var("NOKO_D22_REAL_OCI").as_deref(), Ok("1"));
    let docker = PathBuf::from(std::env::var("NOKO_D22_DOCKER").unwrap());
    let image_a = std::env::var("NOKO_D22_IMAGE_A").unwrap();
    let image_b = std::env::var("NOKO_D22_IMAGE_B").unwrap();
    let marker_a = std::env::var("NOKO_D22_MARKER_A").unwrap();
    let marker_b = std::env::var("NOKO_D22_MARKER_B").unwrap();
    assert_ne!(image_a, image_b);
    assert_ne!(marker_a, marker_b);
    let temp = tempfile::tempdir_in("/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    let host = HostPaths {
        app_root: root.join("app"),
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let work = root.join("work");
    for path in [&host.app_root, &host.owner_home, &host.state_dir, &work] {
        fs::create_dir(path).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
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
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            docker.clone(),
            [image_a.clone(), image_b.clone()],
        )
        .unwrap();
    let env = DefaultContainerOverrides::default();
    write_registry(&host.app_root, &docker, &image_a, &image_b, "a");
    let registry = ContainerRegistry::load(&host.app_root).unwrap();
    let sandbox: Sandbox = serde_json::from_value(json!({"backend":"container"})).unwrap();
    let selection_a = registry
        .resolve_workflow_sandbox(&sandbox, &env, &inventory)
        .unwrap()
        .unwrap();
    let runner = RecordingRunner::default();
    let limits = ContainerLimits {
        minimum_free_mib: 1,
        ..ContainerLimits::default()
    };
    async fn launch(
        selection: &noko_sandbox::WorkflowContainer<'_>,
        policy: &SandboxPolicy,
        host: &HostPaths,
        limits: ContainerLimits,
        runner: &RecordingRunner,
        docker: &Path,
        expected: &str,
    ) {
        let result = run_workflow_container(
            selection,
            policy,
            host,
            limits,
            CommandSpec::new("/opt/noko-d22-fixture"),
            runner,
            CancellationToken::new(),
        )
        .await
        .expect("real OCI launch");
        assert_eq!(
            result.exit_code,
            0,
            "stderr: {}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(String::from_utf8_lossy(&result.stdout).trim(), expected);
        let name = runner.name.lock().unwrap().take().expect("container name");
        let mut inspect = CommandSpec::new(docker);
        inspect.inherit_env = false;
        inspect.args = vec![
            "--host=unix:///var/run/docker.sock".into(),
            "--config=/dev/null".into(),
            "container".into(),
            "ls".into(),
            "--all".into(),
            "--quiet".into(),
            "--filter".into(),
            format!("name=^{name}$"),
        ];
        let removed = runner
            .system
            .run(inspect, CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(
            removed.exit_code,
            0,
            "container query failed: {}",
            String::from_utf8_lossy(&removed.stderr)
        );
        assert!(
            removed.stdout.trim_ascii().is_empty(),
            "container remains after successful run"
        );
    }
    launch(
        &selection_a,
        &policy,
        &host,
        limits,
        &runner,
        &docker,
        &marker_a,
    )
    .await;
    write_registry(&host.app_root, &docker, &image_a, &image_b, "b");
    let updated = ContainerRegistry::load(&host.app_root).unwrap();
    let default = decode_container(json!({"runtime":"default"})).unwrap();
    let selection_b = updated
        .resolve_workflow_execution(&default, &env, &inventory)
        .unwrap();
    launch(
        &selection_b,
        &policy,
        &host,
        limits,
        &runner,
        &docker,
        &marker_b,
    )
    .await;
    let concrete = decode_container(json!({"profile":"a"})).unwrap();
    let selection_a = updated
        .resolve_workflow_execution(&concrete, &env, &inventory)
        .unwrap();
    launch(
        &selection_a,
        &policy,
        &host,
        limits,
        &runner,
        &docker,
        &marker_a,
    )
    .await;
    fs::remove_file(host.app_root.join(REGISTRY_FILE)).unwrap();
    let absent = ContainerRegistry::load(&host.app_root).unwrap();
    assert!(matches!(
        absent.resolve_workflow_sandbox(&sandbox, &env, &inventory),
        Err(WorkflowContainerError::Selection(
            ContainerError::DefaultUnavailable
        ))
    ));
}
