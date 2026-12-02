use super::{ContainerLimits, ToolImage, ToolInvocation, command::tool_command};
use crate::ContainerRuntime;
use noko_fsafe::Identity;
use std::{
    path::PathBuf,
    time::{Duration, SystemTime},
};

fn invocation() -> ToolInvocation {
    ToolInvocation {
        program: "/usr/bin/tool".into(),
        args: vec!["input".into()],
        read_only_files: vec![(
            ("/host/file".into(), Identity { dev: 1, ino: 2 }),
            "/input/file".into(),
        )],
        stdout_limit: 10,
        stderr_limit: 20,
        deadline: SystemTime::now() + Duration::from_secs(10),
    }
}

#[test]
fn tool_image_requires_lowercase_sha256_image_id() {
    assert!(ToolImage::parse(&format!("sha256:{}", "a".repeat(64))).is_ok());
    for value in [
        format!("sha256:{}", "A".repeat(64)),
        format!("sha256:{}", "a".repeat(63)),
        "example:latest".into(),
    ] {
        assert!(ToolImage::parse(&value).is_err());
    }
}

#[test]
fn tool_invocation_rejects_descriptors_stdin_env_and_relative_program() {
    let mut value = invocation();
    value.program = "relative".into();
    assert!(value.validate().is_err());
    value.program = "/usr/../bin/tool".into();
    assert!(value.validate().is_err());
    value.program = "/usr/bin/tool".into();
    for destination in ["/proc/data", "/input/../file", "/usr/bin/tool", "/input"] {
        value.read_only_files[0].1 = destination.into();
        assert!(value.validate().is_err());
    }
    value.read_only_files[0].1 = "/input/file".into();
    value.read_only_files.push(value.read_only_files[0].clone());
    assert!(value.validate().is_err());
    value.read_only_files = (0..5)
        .map(|i| {
            (
                ("/host/file".into(), Identity { dev: 1, ino: 2 }),
                format!("/input/{i}").into(),
            )
        })
        .collect();
    assert!(value.validate().is_err());
    value.read_only_files.clear();
    assert!(value.validate().is_err());
}

#[test]
fn tool_invocation_rejects_mount_option_metacharacters() {
    for bad in [",", "=", "\"", "\n", "\r"] {
        let mut value = invocation();
        value.read_only_files[0].0.0 = format!("/host/path{bad}suffix").into();
        assert!(value.validate().is_err(), "source: {bad:?}");
        value = invocation();
        value.read_only_files[0].1 = format!("/input/path{bad}suffix").into();
        assert!(value.validate().is_err(), "destination: {bad:?}");
    }
}

#[test]
fn tool_command_denies_network_and_pins_read_only_inputs() {
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::Podman] {
        let spec = tool_command(
            invocation(),
            runtime,
            &PathBuf::from("/usr/bin/runtime"),
            ContainerLimits::default(),
            "test",
            "id",
            vec![("/input/file".into(), "/host/stage".into())],
        )
        .unwrap();
        for flag in [
            "--network=none",
            "--workdir=/",
            "--entrypoint=/usr/bin/tool",
            "--read-only",
            "--pull=never",
            "--cap-drop=ALL",
        ] {
            assert!(spec.args.iter().any(|a| a == flag), "missing {flag}");
        }
        if runtime == ContainerRuntime::Podman {
            assert!(spec.args.iter().any(|a| a.starts_with("--timeout=")));
        }
        let recursion = if runtime == ContainerRuntime::Docker {
            "bind-recursive=disabled"
        } else {
            "bind-nonrecursive"
        };
        assert!(spec.args.iter().any(|a| a.contains(recursion)));
        assert!(spec.args.iter().any(|a| a == "--user=65534:65534"));
        assert!(!spec.args.iter().any(|a| a == "--interactive"));
        assert!(
            spec.args
                .iter()
                .any(|a| a.contains("src=/host/stage") && a.ends_with(",readonly"))
        );
        assert_eq!(spec.output_limit, Some(30));
        assert_eq!(spec.stdout_limit, Some(10));
        assert_eq!(spec.stderr_limit, Some(20));
        assert!(!spec.inherit_env);
    }
}

#[test]
fn tool_profile_rejects_apple_container_and_tagged_images() {
    use crate::{ContainerInventory, ToolContainerProfile};
    let mut inventory = ContainerInventory::default();
    let digest = format!("sha256:{}", "a".repeat(64));
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::AppleContainer] {
        inventory
            .register(
                runtime,
                "/usr/bin/runtime".into(),
                [digest.clone(), "image:latest".into()],
            )
            .unwrap();
    }
    let resolved = |runtime, image: &str| inventory.resolve(runtime, Some(image), None).unwrap();
    assert!(
        ToolContainerProfile::new(
            resolved(ContainerRuntime::Docker, &digest),
            ContainerLimits::default()
        )
        .is_ok()
    );
    assert!(
        ToolContainerProfile::new(
            resolved(ContainerRuntime::Docker, "image:latest"),
            ContainerLimits::default()
        )
        .is_err()
    );
    let error = ToolContainerProfile::new(
        resolved(ContainerRuntime::AppleContainer, &digest),
        ContainerLimits::default(),
    )
    .unwrap_err();
    assert!(
        error
            .to_string()
            .contains("Apple Container requires verified workload isolation and shutdown")
    );
}

#[cfg(target_os = "linux")]
mod linux_tests {
    use super::{ContainerLimits, Identity, invocation};
    use crate::{
        ContainerInventory, ContainerRuntime, HostPaths, OciRunError, ToolContainerProfile,
        run_tool_container,
    };
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
    use std::{
        fs, future::Future, os::unix::fs::MetadataExt, path::PathBuf, pin::Pin, sync::Mutex,
    };
    use tokio_util::sync::CancellationToken;

    #[derive(Clone, Copy)]
    enum Mode {
        Mismatch,
        Cancel,
        FailedRemoval,
        Directory,
        Podman,
    }
    struct Stub {
        mode: Mode,
        store: PathBuf,
        calls: Mutex<Vec<String>>,
        expected_deadline: std::time::SystemTime,
    }
    impl ProcessRunner for Stub {
        fn run<'a>(
            &'a self,
            spec: CommandSpec,
            _cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async move {
                let verb = spec.args[2].clone();
                if verb == "run" {
                    assert!(spec.args.iter().any(|a| a == "--network=none"));
                    assert!(spec.args.iter().any(|a| {
                        a.contains(&format!(
                            "src={}",
                            self.store.parent().unwrap().join("input").display()
                        )) && a.contains("dst=/input/file")
                    }));
                    assert_eq!(spec.extra_files.len(), 1);
                    assert_eq!(spec.deadline, Some(self.expected_deadline.into()));
                }
                self.calls.lock().unwrap().push(verb.clone());
                let result = match verb.as_str() {
                    "info" => RunResult {
                        stdout: format!(
                            "{}\n{}\n",
                            if matches!(self.mode, Mode::Podman) {
                                "linux v2 cpu memory pids"
                            } else {
                                "linux true true true true"
                            },
                            self.store.display()
                        )
                        .into_bytes(),
                        ..RunResult::default()
                    },
                    "image" => RunResult {
                        stdout: format!(
                            "{}{} linux{}\n",
                            if matches!(self.mode, Mode::Podman) {
                                ""
                            } else {
                                "sha256:"
                            },
                            if matches!(self.mode, Mode::Mismatch) {
                                "b".repeat(64)
                            } else {
                                "a".repeat(64)
                            },
                            if matches!(self.mode, Mode::Podman) {
                                ""
                            } else {
                                " 0"
                            }
                        )
                        .into_bytes(),
                        ..RunResult::default()
                    },
                    "run" => return Err(ProcrunError::Cancelled),
                    "rm" if matches!(self.mode, Mode::FailedRemoval) => RunResult {
                        exit_code: 1,
                        ..RunResult::default()
                    },
                    "container" => RunResult {
                        stdout: b"still-running\n".to_vec(),
                        ..RunResult::default()
                    },
                    "rm" => RunResult::default(),
                    _ => panic!("unexpected OCI command"),
                };
                Ok(result)
            })
        }
    }
    async fn exercise(mode: Mode) -> (OciRunError, Vec<String>) {
        let tmp = tempfile::tempdir_in("/tmp").unwrap();
        let root = tmp.path().canonicalize().unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let state = root.join("state");
        fs::create_dir(&state).unwrap();
        let file = root.join("input");
        if matches!(mode, Mode::Directory) {
            fs::write(&file, b"synthetic").unwrap();
        } else {
            fs::create_dir(&file).unwrap();
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&file, fs::Permissions::from_mode(0o711)).unwrap();
        }
        let meta = fs::metadata(&file).unwrap();
        let host = HostPaths {
            app_root: root.clone(),
            owner_home: root.clone(),
            state_dir: state.clone(),
        };
        let digest = format!("sha256:{}", "a".repeat(64));
        let mut inventory = ContainerInventory::default();
        let runtime = if matches!(mode, Mode::Podman) {
            ContainerRuntime::Podman
        } else {
            ContainerRuntime::Docker
        };
        inventory
            .register(runtime, "/usr/bin/true".into(), [digest.clone()])
            .unwrap();
        let resolved = inventory.resolve(runtime, Some(&digest), None).unwrap();
        let profile = ToolContainerProfile::new(
            resolved,
            ContainerLimits {
                minimum_free_mib: 1,
                ..ContainerLimits::default()
            },
        )
        .unwrap();
        let mut invoke = invocation();
        invoke.read_only_files = vec![(
            (
                file,
                Identity {
                    dev: meta.dev(),
                    ino: meta.ino(),
                },
            ),
            "/input/file".into(),
        )];
        let runner = Stub {
            mode,
            store: state,
            calls: Mutex::new(Vec::new()),
            expected_deadline: invoke.deadline,
        };
        let error = run_tool_container(&profile, &host, invoke, &runner, CancellationToken::new())
            .await
            .unwrap_err();
        (error, runner.calls.into_inner().unwrap())
    }
    #[tokio::test]
    async fn tool_run_rejects_image_id_mismatch_without_spawning_container() {
        let (error, calls) = exercise(Mode::Mismatch).await;
        assert!(matches!(error, OciRunError::Policy(_)));
        assert_eq!(calls, ["info", "image"]);
    }
    #[tokio::test]
    async fn tool_run_cancellation_removes_container() {
        let (error, calls) = exercise(Mode::Cancel).await;
        assert!(matches!(
            error,
            OciRunError::Process(ProcrunError::Cancelled)
        ));
        assert_eq!(calls, ["info", "image", "run", "rm"]);
    }
    #[tokio::test]
    async fn tool_run_failed_removal_returns_unverified_with_pins() {
        let (error, calls) = exercise(Mode::FailedRemoval).await;
        match error {
            OciRunError::Unverified(owner) => assert_eq!(owner.pinned_sources(), 1),
            other => panic!("unexpected error: {other:?}"),
        }
        assert_eq!(calls, ["info", "image", "run", "rm", "container"]);
    }
    #[tokio::test]
    async fn tool_run_rejects_regular_file_source() {
        let (error, calls) = exercise(Mode::Directory).await;
        assert!(matches!(error, OciRunError::Policy(_)));
        assert_eq!(calls, ["info", "image"]);
    }
    #[tokio::test]
    async fn tool_run_accepts_podman_bare_image_id() {
        let (error, calls) = exercise(Mode::Podman).await;
        assert!(matches!(
            error,
            OciRunError::Process(ProcrunError::Cancelled)
        ));
        assert_eq!(calls, ["info", "image", "run", "rm"]);
    }
}
