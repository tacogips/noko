#![forbid(unsafe_code)]

use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
};

use super::{
    ContainerLimits, OciRunError, WorkflowContainer,
    command::{Launch, command, guest_environment, local_image_id, local_store, mounts},
    require_local, select,
};
use crate::{
    ContainerInventory, ContainerRegistry, ContainerRuntime, HostPaths, NetworkPolicy,
    SandboxBackend, SandboxIpcProfile, SandboxPolicy, validate_sandbox_policy,
};
use noko_procrun::CommandSpec;

struct Fixture {
    _temp: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
}

impl Fixture {
    fn new() -> Self {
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
        }
        for leaf in ["home", "tmp"] {
            fs::create_dir(host.state_dir.join(leaf)).unwrap();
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
            environment: HashMap::from([("FIXTURE".into(), "synthetic=value".into())]),
        };
        Self {
            _temp: temp,
            host,
            policy,
        }
    }
}

#[test]
fn d22_default_is_resolved_exactly_and_legacy_or_missing_guards_fail_closed() {
    let fixture = Fixture::new();
    let target = PathBuf::from("/usr/bin/docker");
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            target.clone(),
            ["workflow:invented".to_owned()],
        )
        .unwrap();
    let registry = ContainerRegistry::parse_toml("[profiles.default-local]\nruntime='docker'\nimage='workflow:invented'\nrunnerPath='/usr/bin/docker'\n").unwrap();
    let env = crate::DefaultContainerOverrides {
        profile: Some("default-local".into()),
        ..Default::default()
    };
    let workflow: noko_workflow::instance::sandbox::Sandbox =
        serde_json::from_str(r#"{"backend":"container"}"#).unwrap();
    let decision = registry
        .resolve_workflow_sandbox(&workflow, &env, &inventory)
        .unwrap()
        .unwrap();
    let admitted = select(&decision, &fixture.policy, ContainerLimits::default()).unwrap();
    assert_eq!(admitted.runtime(), ContainerRuntime::Docker);
    assert_eq!(admitted.runner_path(), target);
    assert_eq!(admitted.image(), "workflow:invented");
    let legacy = WorkflowContainer::LegacyAuto {
        runner_path: None,
        image: Some("workflow:invented"),
    };
    let error = select(&legacy, &fixture.policy, ContainerLimits::default()).unwrap_err();
    assert_eq!(OciRunError::from(error).exit_code(), 125);
    assert!(require_local(ContainerRuntime::AppleContainer, true).is_err());
    assert!(require_local(ContainerRuntime::AppleContainer, false).is_err());
    assert!(require_local(ContainerRuntime::Docker, false).is_err());
    assert!(require_local(ContainerRuntime::Podman, false).is_err());
    assert!(require_local(ContainerRuntime::Podman, true).is_ok());
    assert!(require_local(ContainerRuntime::Docker, true).is_ok());
    let env =
        |value: &str| crate::EnvMap::from([("NOKO_CONTAINER_MIN_FREE_MIB".into(), value.into())]);
    assert_eq!(
        ContainerLimits::from_host_environment(&env("2048"))
            .unwrap()
            .minimum_free_mib,
        2048
    );
    assert!(ContainerLimits::from_host_environment(&env("0")).is_err());
    assert!(ContainerLimits::from_host_environment(&env("unbounded")).is_err());
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn apple_container_entry_rejects_unbound_artifacts_without_spawning() {
    use std::{future::Future, pin::Pin};

    use noko_procrun::{ProcessRunner, ProcrunError, RunResult};
    use tokio_util::sync::CancellationToken;

    struct NoSpawn;
    impl ProcessRunner for NoSpawn {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            panic!("unqualified Apple runtime must not spawn")
        }
    }

    let fixture = Fixture::new();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            PathBuf::from("/usr/bin/true"),
            ["workflow:invented".into()],
        )
        .unwrap();
    let resolved = inventory
        .resolve(
            ContainerRuntime::AppleContainer,
            Some("workflow:invented"),
            None,
        )
        .unwrap();
    let error = super::run_workflow_container(
        &WorkflowContainer::Resolved(resolved),
        &fixture.policy,
        &fixture.host,
        ContainerLimits::default(),
        CommandSpec::new("/bin/true"),
        &NoSpawn,
        CancellationToken::new(),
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

#[test]
fn mounts_and_launch_are_explicit_for_docker_and_podman() {
    let mut fixture = Fixture::new();
    let credential = fixture
        .host
        .owner_home
        .parent()
        .unwrap()
        .join("fixture credential");
    fs::write(&credential, b"invented").unwrap();
    fixture.policy.credential_paths.push(credential.clone());
    let socket = fixture.host.app_root.join("plugin/plugin-api.sock");
    fs::create_dir(socket.parent().unwrap()).unwrap();
    let _owner =
        std::os::unix::net::UnixListener::bind(fixture.host.app_root.join("control.sock")).unwrap();
    let _plugin = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    fixture.policy.ipc = SandboxIpcProfile::PluginIpc;
    let expected = format!("sha256:{}", "a".repeat(64));
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
        let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
        let guest_env = String::from_utf8(guest_environment(&policy).unwrap()).unwrap();
        assert!(guest_env.contains("FIXTURE=synthetic=value\n"));
        assert!(guest_env.contains(&format!("NOKO_SOCKET_PATH={}\n", socket.display())));
        let plan = mounts(&policy).unwrap();
        assert_eq!(
            plan.iter()
                .filter(|mount| mount.path.starts_with(&fixture.host.app_root))
                .count(),
            1
        );
        assert!(
            plan.iter()
                .any(|mount| mount.readonly && mount.path == socket)
        );
        assert!(
            plan.iter()
                .any(|mount| mount.readonly && mount.path == credential)
        );
        assert!(!plan.iter().any(|mount| mount.path == fixture.host.app_root));
        assert!(
            plan.iter()
                .all(|mount| Some(mount.identity) == policy.mount_identity(&mount.path))
        );
        let runner = Path::new("/usr/bin/fixture-runtime");
        let mut guest = CommandSpec::new("/safe/worker");
        guest.args = vec!["literal ; argument".into(), "--pull=always".into()];
        guest.env.push(("UNAPPROVED".into(), "reject".into()));
        guest.stdin = Some(b"stdin".to_vec());
        let built = command(
            guest,
            Launch {
                runtime,
                runner,
                policy: &policy,
                limits: ContainerLimits::default(),
                name: "fixture",
                image_id: &expected,
            },
            plan.into_iter()
                .enumerate()
                .map(|(index, mount)| (mount, format!("/proc/123/fd/{}", index + 4))),
        )
        .unwrap();
        let args = &built.args;
        assert_eq!(built.path, runner);
        assert!(!built.inherit_env);
        assert!(built.env.is_empty());
        assert_eq!(built.output_limit, Some(128 * 1024 * 1024));
        assert!(
            args.iter()
                .all(|arg| !arg.contains("synthetic=value") && !arg.contains("control.sock"))
        );
        for exact in [
            "--pull=never",
            "--network=none",
            "--cap-drop=ALL",
            "--read-only",
            "--security-opt=no-new-privileges",
            "--privileged=false",
            "--rm",
            "--pids-limit=128",
            "--env-file=/proc/self/fd/3",
            "--entrypoint=/safe/worker",
            "--interactive",
            "--memory-swap=512m",
        ] {
            assert!(args.iter().any(|arg| arg == exact), "{exact}");
        }
        assert_eq!(
            &args[args.len() - 4..],
            ["--", &expected, "literal ; argument", "--pull=always"]
        );
        let socket_mount = args
            .iter()
            .find(|arg| arg.starts_with("--mount=") && arg.contains("plugin-api.sock"))
            .unwrap();
        assert!(socket_mount.contains("src=/proc/123/fd/") && socket_mount.ends_with("readonly"));
        match runtime {
            ContainerRuntime::Docker => assert!(socket_mount.contains("bind-recursive=disabled")),
            ContainerRuntime::Podman => assert!(socket_mount.contains("bind-nonrecursive")),
            ContainerRuntime::AppleContainer => unreachable!(),
        }
    }
}

#[test]
fn malformed_metadata_and_unsafe_mount_arguments_fail_closed() {
    let mut fixture = Fixture::new();
    let unsafe_mount = fixture
        .policy
        .working_dir
        .parent()
        .unwrap()
        .join("fixture,ro");
    fs::create_dir(&unsafe_mount).unwrap();
    fixture.policy.read_paths.push(unsafe_mount);
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    assert!(mounts(&admitted).is_err());
    fixture
        .policy
        .environment
        .insert("FIXTURE".into(), "first\nINJECT=second".into());
    let admitted = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    assert!(guest_environment(&admitted).is_err());
    assert!(
        local_store(
            b"linux true true true true\n/var/lib/docker\n",
            ContainerRuntime::Docker
        )
        .is_some()
    );
    assert!(
        local_store(
            b"linux true false true true\n/var/lib/docker\n",
            ContainerRuntime::Docker
        )
        .is_none()
    );
    assert!(
        local_store(
            b"linux v2 cpuset memory cpu pids \n/var/lib/containers",
            ContainerRuntime::Podman
        )
        .is_some()
    );
    assert!(
        local_store(
            b"linux v2 pids cpu \n/var/lib/containers",
            ContainerRuntime::Podman
        )
        .is_none()
    );
    let id = format!("sha256:{}", "a".repeat(64));
    assert_eq!(
        local_image_id(
            format!("{id} linux 0\n").as_bytes(),
            ContainerRuntime::Docker
        ),
        Some(id.clone())
    );
    assert!(
        local_image_id(
            format!("{id} linux 1\n").as_bytes(),
            ContainerRuntime::Docker
        )
        .is_none()
    );
    assert_eq!(
        local_image_id(format!("{id} linux\n").as_bytes(), ContainerRuntime::Podman),
        Some("a".repeat(64))
    );
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn injected_local_engine_honors_d22_identity_and_cleans_up_cancellation() {
    use std::{future::Future, io::Read, os::unix::fs::PermissionsExt, pin::Pin, sync::Mutex};

    use noko_procrun::{ProcessRunner, ProcrunError, RunResult};
    use tokio_util::sync::CancellationToken;

    struct Stub {
        runtime: ContainerRuntime,
        store: PathBuf,
        calls: Mutex<Vec<String>>,
        run_name: Mutex<Option<String>>,
    }

    impl ProcessRunner for Stub {
        fn run<'a>(
            &'a self,
            mut spec: CommandSpec,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                assert!(!spec.inherit_env);
                assert!(spec.deadline.is_some());
                assert_eq!(spec.path, Path::new("/usr/bin/true"));
                let verb = spec.args[2].clone();
                self.calls.lock().unwrap().push(verb.clone());
                let stdout = match verb.as_str() {
                    "info" => {
                        let capabilities = if self.runtime == ContainerRuntime::Docker {
                            "linux true true true true"
                        } else {
                            "linux v2 cpu memory pids"
                        };
                        format!("{capabilities}\n{}\n", self.store.display()).into_bytes()
                    }
                    "image" => {
                        assert_eq!(spec.args.last().unwrap(), "workflow:invented");
                        let volumes = if self.runtime == ContainerRuntime::Docker {
                            " 0"
                        } else {
                            ""
                        };
                        format!("sha256:{} linux{volumes}\n", "b".repeat(64)).into_bytes()
                    }
                    "run" => {
                        assert_eq!(spec.extra_files.len(), 1);
                        let mut env = String::new();
                        fs::File::from(spec.extra_files.remove(0))
                            .read_to_string(&mut env)
                            .unwrap();
                        assert!(env.contains("FIXTURE=synthetic=value\n"));
                        assert!(spec.env.iter().all(|(key, _)| key != "FIXTURE"));
                        let id = "b".repeat(64);
                        let expected = if self.runtime == ContainerRuntime::Docker {
                            format!("sha256:{id}")
                        } else {
                            id
                        };
                        assert_eq!(spec.args.last().unwrap(), &expected);
                        assert!(spec.args.iter().any(|value| value == "--pull=never"));
                        let name = spec
                            .args
                            .iter()
                            .find_map(|arg| arg.strip_prefix("--name="))
                            .unwrap();
                        assert_eq!(name.len(), "noko-oci-".len() + 32);
                        *self.run_name.lock().unwrap() = Some(name.to_owned());
                        cancel.cancel();
                        return Err(ProcrunError::Cancelled);
                    }
                    "rm" => {
                        assert!(!cancel.is_cancelled());
                        assert_eq!(spec.args.last(), self.run_name.lock().unwrap().as_ref());
                        // Only Podman needs its stop timeout removed.
                        assert_eq!(
                            spec.args.iter().any(|value| value == "--time=0"),
                            self.runtime == ContainerRuntime::Podman
                        );
                        Vec::new()
                    }
                    _ => panic!("unexpected synthetic runtime invocation: {verb}"),
                };
                Ok(RunResult {
                    stdout,
                    ..RunResult::default()
                })
            })
        }
    }

    for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
        let fixture = Fixture::new();
        fs::set_permissions(&fixture.host.state_dir, fs::Permissions::from_mode(0o700)).unwrap();
        for leaf in ["home", "tmp"] {
            fs::set_permissions(
                fixture.host.state_dir.join(leaf),
                fs::Permissions::from_mode(0o700),
            )
            .unwrap();
        }
        let mut inventory = ContainerInventory::default();
        let runner = PathBuf::from("/usr/bin/true");
        inventory
            .register(runtime, runner, ["workflow:invented".into()])
            .unwrap();
        let resolved = inventory
            .resolve(runtime, Some("workflow:invented"), None)
            .unwrap();
        let stub = Stub {
            runtime,
            store: fixture.host.state_dir.clone(),
            calls: Mutex::new(Vec::new()),
            run_name: Mutex::new(None),
        };
        let result = super::run_workflow_container(
            &WorkflowContainer::Resolved(resolved),
            &fixture.policy,
            &fixture.host,
            ContainerLimits {
                minimum_free_mib: 1,
                ..ContainerLimits::default()
            },
            CommandSpec::new("/bin/true"),
            &stub,
            CancellationToken::new(),
        )
        .await;
        let error = result.unwrap_err();
        assert_eq!(
            error.exit_code(),
            130,
            "{runtime:?}: {error:?}, calls={:?}",
            stub.calls.lock().unwrap()
        );
        assert_eq!(
            stub.calls.into_inner().unwrap(),
            ["info", "image", "run", "rm"]
        );
    }
}

#[test]
fn failed_oci_cleanup_retains_identity_and_source_pin() {
    use std::os::fd::OwnedFd;
    let file = tempfile::tempfile().unwrap();
    let pin: OwnedFd = file.into();
    let error = super::cleanup_outcome(
        Err(OciRunError::Cleanup),
        "container-test".into(),
        noko_procrun::ProcessResources::new(vec![pin]),
    )
    .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    match error {
        OciRunError::Unverified(owner) => {
            assert_eq!(owner.container_name(), "container-test");
            assert_eq!(owner.pinned_sources(), 1);
            assert!(owner.pins.descriptors()[0].try_clone().is_ok());
        }
        other => panic!("unexpected cleanup result: {other}"),
    }
}

#[cfg(target_os = "linux")]
#[test]
fn helper_workload_bounds_stdin_before_creation() {
    let fixture = Fixture::new();
    let policy = validate_sandbox_policy(&fixture.policy, &fixture.host).unwrap();
    let mut command = CommandSpec::new("/bin/tool");
    assert!(
        crate::mount_broker::Workload::from_approved(&command, &policy, ContainerLimits::default())
            .is_ok()
    );
    command.stdin = Some(Vec::new());
    assert!(
        crate::mount_broker::Workload::from_approved(&command, &policy, ContainerLimits::default())
            .is_ok()
    );
    command.stdin = Some(b"payload".to_vec());
    assert!(
        crate::mount_broker::Workload::from_approved(&command, &policy, ContainerLimits::default())
            .is_ok()
    );
    command.stdin = Some(vec![0; crate::MAX_STDIO_INPUT as usize + 1]);
    assert!(
        crate::mount_broker::Workload::from_approved(&command, &policy, ContainerLimits::default())
            .is_err()
    );
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn only_podman_removal_skips_the_stop_timeout() {
    assert_eq!(
        super::removal_arguments(ContainerRuntime::Docker, "node"),
        ["rm", "--force", "--volumes", "--", "node"]
    );
    assert_eq!(
        super::removal_arguments(ContainerRuntime::Podman, "node"),
        ["rm", "--force", "--volumes", "--time=0", "--", "node"]
    );
}

#[test]
fn removal_verification_matches_only_the_exact_container_name() {
    for (runtime, expected) in [
        (ContainerRuntime::Docker, "name=^/noko-oci-0a1b$"),
        // No leading slash: libpod container names do not carry one.
        (ContainerRuntime::Podman, "name=^noko-oci-0a1b$"),
    ] {
        assert_eq!(
            super::command::removal_query(runtime, "noko-oci-0a1b"),
            ["container", "ls", "--all", "--quiet", "--filter", expected]
        );
    }
    assert_eq!(
        super::command::removal_query(ContainerRuntime::Podman, "a.b+c")[5],
        r"name=^a\.b\+c$"
    );
}
