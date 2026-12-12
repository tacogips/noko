#![forbid(unsafe_code)]

use super::*;
use crate::{
    ContainerInventory, ContainerRegistry, ContainerSelection, ContainerTarget,
    DefaultContainerOverrides, GuestSettings, NetworkPolicy, SandboxBackend,
};
use std::{future::Future, os::unix::fs::PermissionsExt, pin::Pin, sync::Mutex};

const ID: &str = "855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca";

#[derive(Default)]
struct Engine {
    calls: Mutex<Vec<(Vec<String>, String)>>,
    fail_run: bool,
    fail_removal: bool,
    /// The archive the engine received, replayed when it is read back.
    copied: Mutex<Vec<u8>>,
    /// Return different content than was copied in.
    tamper: bool,
}

impl ProcessRunner for Engine {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let mut result = RunResult::default();
            let mut environment = String::new();
            for fd in spec.extra_files {
                std::io::Read::read_to_string(&mut std::fs::File::from(fd), &mut environment)
                    .unwrap();
            }
            let has = |name: &str| spec.args.iter().any(|arg| arg == name);
            let podman = spec.args.iter().any(|arg| arg.starts_with("--remote="));
            if has("info") {
                result.stdout = if podman {
                    b"linux v2 cpu memory pids \n/var/lib/containers\n".to_vec()
                } else {
                    b"linux true true true true\n/var/lib/docker\n".to_vec()
                };
            } else if has("inspect") {
                result.stdout = if podman {
                    format!("{ID} linux\n").into_bytes()
                } else {
                    format!("sha256:{ID} linux 0\n").into_bytes()
                };
            } else if has("cp") {
                let mut copied = self.copied.lock().unwrap();
                match &spec.stdin {
                    Some(archive) => copied.clone_from(archive),
                    None => {
                        result.stdout.clone_from(&copied);
                        if self.tamper {
                            // The first content byte of the first file.
                            let at = result
                                .stdout
                                .windows(2)
                                .position(|pair| pair == b"#!")
                                .unwrap();
                            result.stdout[at + 2] ^= 1;
                        }
                    }
                }
            } else if has("run") && self.fail_run {
                result.exit_code = 125;
            } else if (has("rm") || has("ls")) && self.fail_removal {
                result.exit_code = 1;
            }
            self.calls.lock().unwrap().push((spec.args, environment));
            Ok(result)
        })
    }
}

struct Fixture {
    _temp: tempfile::TempDir,
    host: HostPaths,
    policy: SandboxPolicy,
    runner: PathBuf,
}

fn fixture() -> Fixture {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["app", "home", "state"] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    let runner = root.join("docker");
    std::fs::write(&runner, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&runner, std::fs::Permissions::from_mode(0o700)).unwrap();
    Fixture {
        host: HostPaths {
            app_root: root.join("app"),
            owner_home: root.join("home"),
            state_dir: root.join("state"),
        },
        policy: SandboxPolicy {
            backend: SandboxBackend::Container,
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: root.join("state"),
            read_paths: vec![],
            write_paths: vec![],
            deny_write_paths: vec![],
            credential_paths: vec![],
            environment: [("GREETING".to_owned(), "hi".to_owned())].into(),
        },
        runner,
        _temp: temp,
    }
}

fn target(fixture: &Fixture, endpoint: Option<&str>, guest: GuestSettings) -> ResolvedContainer {
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            fixture.runner.clone(),
            ["image:local".to_owned()],
        )
        .unwrap();
    if let Some(endpoint) = endpoint {
        inventory
            .set_endpoint(ContainerRuntime::Docker, endpoint)
            .unwrap();
    }
    ContainerRegistry::parse_toml("")
        .unwrap()
        .resolve(
            &ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime: ContainerRuntime::Docker,
                image: Some("image:local".into()),
                runner_path: None,
            }),
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap()
        .with_guest(guest)
}

async fn launch(
    fixture: &Fixture,
    resolved: &ResolvedContainer,
    engine: &Engine,
) -> Result<RunResult, OciRunError> {
    let mut command = CommandSpec::new("node");
    command.args = vec!["/app/main.js".into()];
    run(
        resolved,
        &fixture.policy,
        &fixture.host,
        ContainerLimits {
            memory_mib: 256,
            pids: 64,
            minimum_free_mib: 1,
            ..Default::default()
        },
        command,
        engine,
        CancellationToken::new(),
    )
    .await
}

#[tokio::test]
async fn selected_engine_runs_without_host_mounts() {
    let fixture = fixture();
    let resolved = target(
        &fixture,
        Some("unix:///tmp/engine.sock"),
        GuestSettings {
            working_dir: Some("/app".into()),
            scratch: Some("/workspace".into()),
            bundle: None,
        },
    );
    let engine = Engine::default();
    launch(&fixture, &resolved, &engine).await.unwrap();
    let calls = engine.calls.lock().unwrap();
    assert_eq!(calls.len(), 3, "{calls:?}");
    for (args, _) in calls.iter() {
        assert_eq!(args[0], "--host=unix:///tmp/engine.sock", "{args:?}");
    }
    let (run, environment) = &calls[2];
    for flag in [
        "--network=none",
        "--read-only",
        "--cap-drop=ALL",
        "--memory=256m",
        "--pids-limit=64",
        "--workdir=/app",
        "--entrypoint=node",
        "--tmpfs=/workspace:rw,nosuid,nodev,mode=1777",
        if cfg!(target_os = "macos") {
            "--env-file=/dev/fd/3"
        } else {
            "--env-file=/proc/self/fd/3"
        },
    ] {
        assert!(run.iter().any(|arg| arg == flag), "{flag}: {run:?}");
    }
    // The client reads an empty private directory, which is removed again, so
    // it prints no configuration warning on the node's stderr.
    for (args, _) in calls.iter() {
        let config = args[1].strip_prefix("--config=").unwrap();
        assert!(
            Path::new(config).starts_with(&fixture.host.state_dir),
            "{args:?}"
        );
        assert!(!Path::new(config).exists(), "{args:?}");
    }
    assert!(
        !run.iter()
            .any(|arg| arg.starts_with("--mount") || arg.starts_with("--volume") || arg == "-v"),
        "{run:?}"
    );
    assert_eq!(
        &run[run.len() - 3..],
        ["--", &format!("sha256:{ID}"), "/app/main.js"]
    );
    assert!(environment.contains("GREETING=hi\n"), "{environment}");
}

#[tokio::test]
async fn a_policy_that_shares_host_paths_never_starts_the_engine() {
    let mut fixture = fixture();
    fixture
        .policy
        .read_paths
        .push(fixture.host.owner_home.clone());
    let resolved = target(&fixture, None, GuestSettings::default());
    let engine = Engine::default();
    let error = launch(&fixture, &resolved, &engine).await.unwrap_err();
    assert!(error.to_string().contains("no host paths"), "{error}");
    assert!(engine.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_failed_launch_removes_the_container_or_keeps_ownership() {
    let fixture = fixture();
    let resolved = target(&fixture, None, GuestSettings::default());
    for (fail_removal, unverified) in [(false, false), (true, true)] {
        let engine = Engine {
            fail_run: true,
            fail_removal,
            ..Default::default()
        };
        let error = launch(&fixture, &resolved, &engine).await.unwrap_err();
        assert_eq!(
            matches!(error, OciRunError::Unverified(_)),
            unverified,
            "{error}"
        );
        let calls = engine.calls.lock().unwrap();
        assert!(
            calls[3..]
                .iter()
                .any(|(args, _)| args.iter().any(|arg| arg == "rm")),
            "{calls:?}"
        );
        assert_eq!(calls[0].0[0], "--host=unix:///var/run/docker.sock");
    }
}

#[tokio::test]
async fn podman_runs_on_a_selected_endpoint_and_locally_without_host_mounts() {
    for endpoint in [Some("unix:///tmp/podman.sock"), None] {
        let fixture = fixture();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::Podman,
                fixture.runner.clone(),
                ["image:local".to_owned()],
            )
            .unwrap();
        if let Some(endpoint) = endpoint {
            inventory
                .set_endpoint(ContainerRuntime::Podman, endpoint)
                .unwrap();
        }
        let resolved = ContainerRegistry::parse_toml("")
            .unwrap()
            .resolve(
                &ContainerSelection::Concrete(ContainerTarget::Runtime {
                    runtime: ContainerRuntime::Podman,
                    image: Some("image:local".into()),
                    runner_path: None,
                }),
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap()
            .with_guest(GuestSettings {
                working_dir: Some("/app".into()),
                scratch: Some("/workspace".into()),
                bundle: None,
            });
        let engine = Engine::default();
        launch(&fixture, &resolved, &engine).await.unwrap();
        let calls = engine.calls.lock().unwrap();
        assert_eq!(calls.len(), 3, "{calls:?}");
        let global: &[&str] = match endpoint {
            Some(_) => &["--remote=true", "--url=unix:///tmp/podman.sock"],
            None => &["--remote=false", "--default-mounts-file=/dev/null"],
        };
        for (args, _) in calls.iter() {
            assert_eq!(&args[..2], global, "{args:?}");
        }
        let run = &calls[2].0;
        for flag in [
            "--network=none",
            "--read-only",
            "--cap-drop=ALL",
            "--image-volume=ignore",
            "--read-only-tmpfs=false",
            "--workdir=/app",
            "--entrypoint=node",
            "--tmpfs=/workspace:rw,nosuid,nodev,mode=1777",
        ] {
            assert!(run.iter().any(|arg| arg == flag), "{flag}: {run:?}");
        }
        // The remote client rejects this option.
        assert_eq!(
            run.iter().any(|arg| arg == "--env-host=false"),
            endpoint.is_none()
        );
        assert!(
            !run.iter()
                .any(|arg| arg.starts_with("--mount") || arg.starts_with("--volume")),
            "{run:?}"
        );
        assert_eq!(&run[run.len() - 3..], ["--", ID, "/app/main.js"]);
    }
}

fn delivered(fixture: &Fixture) -> ResolvedContainer {
    use noko_workflow::guest_bundle::{BundleFile, GuestBundle};
    let bundle = GuestBundle::new(vec![BundleFile {
        path: "scripts/run.sh".into(),
        executable: true,
        bytes: b"#!/bin/sh\necho hi\n".to_vec(),
    }])
    .unwrap();
    target(
        fixture,
        None,
        GuestSettings {
            bundle: Some(std::sync::Arc::new(bundle)),
            ..Default::default()
        },
    )
}

fn verb(args: &[String]) -> &str {
    args.iter()
        .find(|arg| !arg.starts_with("--"))
        .map_or("", String::as_str)
}

#[tokio::test]
async fn bundle_files_are_copied_verified_and_mounted_read_only() {
    let fixture = fixture();
    let resolved = delivered(&fixture);
    let engine = Engine::default();
    launch(&fixture, &resolved, &engine).await.unwrap();
    let calls = engine.calls.lock().unwrap();
    let verbs: Vec<_> = calls.iter().map(|(args, _)| verb(args)).collect();
    assert_eq!(
        verbs,
        [
            "info", "image", "volume", "create", "cp", "cp", "rm", "run", "volume"
        ],
        "{calls:?}"
    );
    // No host path is bound anywhere; the run mounts the volume read-only.
    assert!(
        !calls
            .iter()
            .flat_map(|(args, _)| args)
            .any(|arg| arg.starts_with("--mount") || arg.starts_with("--volume=/")),
        "{calls:?}"
    );
    let volume = calls[7]
        .0
        .iter()
        .find_map(|arg| arg.strip_prefix("--volume="))
        .unwrap();
    assert!(volume.starts_with("noko-bundle-"), "{volume}");
    assert!(volume.ends_with(":/noko/bundle:ro,nocopy"), "{volume}");
    assert!(calls[8].0.iter().any(|arg| arg == "rm"), "{calls:?}");
}

#[tokio::test]
async fn a_digest_mismatch_after_the_copy_never_starts_the_node() {
    let fixture = fixture();
    let resolved = delivered(&fixture);
    let engine = Engine {
        tamper: true,
        ..Default::default()
    };
    let error = launch(&fixture, &resolved, &engine).await.unwrap_err();
    assert!(
        matches!(&error, OciRunError::Policy(error) if error.to_string().contains("digest")),
        "{error:?}"
    );
    let calls = engine.calls.lock().unwrap();
    assert!(
        !calls.iter().any(|(args, _)| verb(args) == "run"),
        "{calls:?}"
    );
    // The loader container and the volume are both removed.
    let verbs: Vec<_> = calls.iter().map(|(args, _)| verb(args)).collect();
    assert_eq!(&verbs[verbs.len() - 2..], ["rm", "volume"], "{calls:?}");
}

#[tokio::test]
async fn a_working_directory_naming_an_empty_bundle_directory_is_refused() {
    use noko_workflow::guest_bundle::{BundleFile, GuestBundle};
    let fixture = fixture();
    let bundle = GuestBundle::new(vec![BundleFile {
        path: "scripts/run.sh".into(),
        executable: true,
        bytes: b"echo hi\n".to_vec(),
    }])
    .unwrap();
    for (dir, refused) in [
        ("/noko/bundle/empty", true),
        ("/noko/bundle/scripts", false),
    ] {
        let resolved = target(
            &fixture,
            None,
            GuestSettings {
                bundle: Some(std::sync::Arc::new(bundle.clone())),
                working_dir: Some(dir.into()),
                ..Default::default()
            },
        );
        let engine = Engine::default();
        let result = launch(&fixture, &resolved, &engine).await;
        if refused {
            let error = result.unwrap_err();
            assert!(
                error.to_string().contains("holds no files"),
                "{dir}: {error:?}"
            );
            let calls = engine.calls.lock().unwrap();
            assert!(
                !calls.iter().any(|(args, _)| verb(args) == "run"),
                "{calls:?}"
            );
        } else {
            result.unwrap();
        }
    }
}
