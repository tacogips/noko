use super::*;
use std::{path::PathBuf, sync::Mutex};

#[derive(Clone, Copy)]
enum Behavior {
    Normal,
    FailRun,
    Retain,
    Cancel,
    Swap,
    ShadowSwap,
    PopulateShadow,
}
struct FakeCli {
    calls: Mutex<Vec<CommandSpec>>,
    behavior: Behavior,
    work: PathBuf,
    name: Mutex<String>,
}
impl FakeCli {
    fn new(behavior: Behavior, work: PathBuf) -> Self {
        Self {
            calls: Mutex::new(Vec::new()),
            behavior,
            work,
            name: Mutex::new(String::new()),
        }
    }
}
impl ProcessRunner for FakeCli {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let args = spec.args.clone();
            self.calls.lock().unwrap().push(spec);
            let mut result = RunResult::default();
            match args.first().map(String::as_str) {
                Some("image") => result.stdout = include_bytes!("image-inspect.json").to_vec(),
                Some("run") => {
                    *self.name.lock().unwrap() = args[2].clone();
                    match self.behavior {
                        Behavior::FailRun => result.exit_code = 125,
                        Behavior::Cancel => {
                            cancel.cancelled().await;
                            return Err(ProcrunError::Cancelled);
                        }
                        Behavior::ShadowSwap => {
                            let path = self.work.join(".noko/plugins");
                            std::fs::rename(&path, self.work.join(".noko/plugins-old")).unwrap();
                            std::fs::create_dir(&path).unwrap();
                            tokio::time::sleep(std::time::Duration::from_millis(60)).await;
                        }
                        Behavior::PopulateShadow => {
                            std::fs::write(
                                self.work.join(".noko/plugins/guest-data"),
                                b"untrusted",
                            )
                            .unwrap();
                        }
                        Behavior::Swap => {
                            std::fs::rename(&self.work, self.work.with_extension("old")).unwrap();
                            std::fs::create_dir(&self.work).unwrap();
                            tokio::time::sleep(std::time::Duration::from_millis(60)).await;
                        }
                        _ => {}
                    }
                }
                Some("inspect") => {
                    result.stdout = serde_json::to_vec(
                        &serde_json::json!([{ "id": *self.name.lock().unwrap() }]),
                    )
                    .unwrap()
                }
                Some("list") if args.len() == 3 && matches!(self.behavior, Behavior::Retain) => {
                    result.stdout = format!("{}\n", self.name.lock().unwrap()).into_bytes()
                }
                _ => {}
            }
            Ok(result)
        })
    }
}
async fn execute(
    f: &AdmittedFixture,
    runner: &FakeCli,
    token: CancellationToken,
) -> Result<RunResult, noko_sandbox::OciRunError> {
    run_workflow_container_admitted(
        &f.decision,
        &f.policy,
        &f.host,
        ContainerLimits::default(),
        CommandSpec::new("/bin/true"),
        runner,
        token,
        Some(&f.admission),
    )
    .await
}
fn run_args(runner: &FakeCli) -> Vec<String> {
    runner
        .calls
        .lock()
        .unwrap()
        .iter()
        .find(|c| c.args.first().is_some_and(|a| a == "run"))
        .unwrap()
        .args
        .clone()
}
#[tokio::test]
async fn apple_launch_argv_exact() {
    let f = AdmittedFixture::new().await;
    let runner = FakeCli::new(Behavior::Normal, f.policy.working_dir.clone());
    execute(&f, &runner, CancellationToken::new())
        .await
        .unwrap();
    let calls = runner.calls.lock().unwrap();
    assert_eq!(calls[0].args, ["list", "--all", "--quiet"]);
    assert!(!calls[0].inherit_env);
    assert_eq!(
        calls[0].env,
        [(
            "CONTAINER_INSTALL_ROOT".to_owned(),
            f.admission
                .cli_path()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .to_str()
                .unwrap()
                .to_owned()
        )]
    );
    drop(calls);
    let args = run_args(&runner);
    let name = &args[2];
    assert!(name.starts_with("noko-") && name.len() == 37);
    use std::os::unix::fs::MetadataExt;
    let custody = f.host.app_root.join("sandbox/apple-custody");
    let metadata = std::fs::metadata(&custody).unwrap();
    let mut expected: Vec<String> = vec![
        "run".into(),
        "--name".into(),
        name.clone(),
        "--label".into(),
        format!("noko.custody={:x}-{:x}", metadata.dev(), metadata.ino()),
        "--label".into(),
        format!("noko.attempt={}", &name[5..]),
        "--read-only".into(),
        "--cap-drop".into(),
        "ALL".into(),
        "--cpus".into(),
        ContainerLimits::default().cpus.to_string(),
        "--memory".into(),
        format!("{}M", ContainerLimits::default().memory_mib),
        "--ulimit".into(),
        format!(
            "nproc={}:{}",
            ContainerLimits::default().pids,
            ContainerLimits::default().pids
        ),
        "--progress".into(),
        "none".into(),
        "--env-file".into(),
        "/dev/fd/3".into(),
        "--workdir".into(),
        f.policy.working_dir.to_string_lossy().into_owned(),
        "--entrypoint".into(),
        "/bin/true".into(),
        "--network".into(),
        "none".into(),
        "--no-dns".into(),
    ];
    for path in [&f.host.state_dir, &f.policy.working_dir] {
        expected.extend([
            "--mount".into(),
            format!("type=bind,source={0},target={0}", path.display()),
        ]);
    }
    let shadow = custody.join("stages").join(&name[5..]).join("shadow-0");
    expected.extend([
        "--mount".into(),
        format!(
            "type=bind,source={},target={},readonly",
            shadow.display(),
            f.policy.working_dir.join(".noko/plugins").display()
        ),
    ]);
    expected.extend([
        "--".into(),
        "synthetic:local@sha256:855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca"
            .into(),
    ]);
    assert_eq!(args, expected);
}
#[tokio::test]
async fn apple_network_denied_uses_none() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::Normal, f.policy.working_dir.clone());
    execute(&f, &r, CancellationToken::new()).await.unwrap();
    assert!(
        run_args(&r)
            .windows(3)
            .any(|w| w == ["--network", "none", "--no-dns"])
    );
}
#[tokio::test]
async fn apple_network_egress_uses_default() {
    let mut f = AdmittedFixture::new().await;
    f.policy.network = NetworkPolicy::EgressAllowed;
    let r = FakeCli::new(Behavior::Normal, f.policy.working_dir.clone());
    execute(&f, &r, CancellationToken::new()).await.unwrap();
    assert!(
        run_args(&r)
            .windows(2)
            .any(|w| w == ["--network", "default"])
    );
}
#[tokio::test]
async fn apple_d24_forbidden_binary_absent_from_stage() {
    use std::os::unix::fs::PermissionsExt;
    let mut f = AdmittedFixture::new().await;
    let forbidden = f._temp.path().join("noko-forbidden");
    std::fs::write(&forbidden, "synthetic").unwrap();
    std::fs::set_permissions(&forbidden, std::fs::Permissions::from_mode(0o755)).unwrap();
    f.policy.read_paths.push(forbidden);
    let r = FakeCli::new(Behavior::Normal, f.policy.working_dir.clone());
    assert_eq!(
        execute(&f, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    assert!(
        r.calls
            .lock()
            .unwrap()
            .iter()
            .all(|c| c.args.first().is_none_or(|a| a != "run"))
    );
    assert_eq!(
        std::fs::read_dir(f.host.app_root.join("sandbox/apple-custody/stages"))
            .unwrap()
            .count(),
        0
    );
}
pub(super) async fn assert_no_host_fallback_on_apple_failure() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::FailRun, f.policy.working_dir.clone());
    assert_eq!(
        execute(&f, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    let calls = r.calls.lock().unwrap();
    assert!(
        calls
            .iter()
            .any(|c| c.args.first().is_some_and(|a| a == "run"))
    );
    assert!(calls.iter().all(|c| c.path == f.admission.cli_path()));
}
#[tokio::test]
async fn apple_cleanup_unverified_retains_owner() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::Retain, f.policy.working_dir.clone());
    let error = execute(&f, &r, CancellationToken::new()).await.unwrap_err();
    assert!(matches!(error, noko_sandbox::OciRunError::Unverified(_)));
    assert_eq!(
        std::fs::read_dir(f.host.app_root.join("sandbox/apple-custody/records"))
            .unwrap()
            .filter(|entry| entry
                .as_ref()
                .unwrap()
                .path()
                .extension()
                .is_some_and(|ext| ext == "json"))
            .count(),
        1
    );
}
#[tokio::test]
async fn apple_cancel_stops_container() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::Cancel, f.policy.working_dir.clone());
    let token = CancellationToken::new();
    let trigger = token.clone();
    let future = async {
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        trigger.cancel();
    };
    let (result, ()) = tokio::join!(execute(&f, &r, token), future);
    assert!(result.is_err());
    assert!(
        r.calls
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.args.first().is_some_and(|a| a == "stop"))
    );
}
#[tokio::test]
async fn apple_writable_mount_swap_detected() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::Swap, f.policy.working_dir.clone());
    let error = execute(&f, &r, CancellationToken::new()).await.unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert!(
        r.calls
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.args.first().is_some_and(|a| a == "stop"))
    );
}

#[tokio::test]
async fn apple_shadow_target_swap_detected() {
    let f = AdmittedFixture::new().await;
    let r = FakeCli::new(Behavior::ShadowSwap, f.policy.working_dir.clone());
    let error = execute(&f, &r, CancellationToken::new()).await.unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert!(
        r.calls
            .lock()
            .unwrap()
            .iter()
            .any(|c| c.args.first().is_some_and(|a| a == "stop"))
    );
}

#[tokio::test]
async fn apple_missing_workspace_plugin_target_is_created_and_shadowed() {
    use std::os::unix::fs::PermissionsExt;
    let f = AdmittedFixture::new().await;
    let parent = f.policy.working_dir.join(".noko");
    std::fs::remove_dir_all(&parent).unwrap();
    let runner = FakeCli::new(Behavior::Normal, f.policy.working_dir.clone());
    execute(&f, &runner, CancellationToken::new())
        .await
        .unwrap();
    let target = parent.join("plugins");
    assert_eq!(
        std::fs::metadata(&parent).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&target).unwrap().permissions().mode() & 0o777,
        0o700
    );
    let args = run_args(&runner);
    let workspace = args
        .iter()
        .position(|arg| {
            arg == &format!(
                "type=bind,source={0},target={0}",
                f.policy.working_dir.display()
            )
        })
        .unwrap();
    let shadow = args
        .iter()
        .position(|arg| arg.contains(&format!(",target={},readonly", target.display())))
        .unwrap();
    assert!(shadow > workspace);
}

#[tokio::test]
async fn apple_populated_created_target_is_quarantined_and_fails_closed() {
    let f = AdmittedFixture::new().await;
    let parent = f.policy.working_dir.join(".noko");
    std::fs::remove_dir_all(&parent).unwrap();
    let runner = FakeCli::new(Behavior::PopulateShadow, f.policy.working_dir.clone());
    let error = execute(&f, &runner, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert!(!parent.join("plugins/guest-data").exists());
    let quarantine = f.host.app_root.join("sandbox/apple-custody/quarantine");
    let found = std::fs::read_dir(quarantine).unwrap().any(|entry| {
        let path = entry.unwrap().path();
        std::fs::read(path.join("entry/guest-data")).is_ok_and(|bytes| bytes == b"untrusted")
    });
    assert!(found, "guest data must be retained in custody quarantine");
}

#[tokio::test]
async fn apple_existing_shadow_quarantines_added_entries_and_preserves_originals() {
    let f = AdmittedFixture::new().await;
    let target = f.policy.working_dir.join(".noko/plugins");
    std::fs::create_dir_all(&target).unwrap();
    std::fs::write(target.join("host-data"), b"legitimate").unwrap();
    let runner = FakeCli::new(Behavior::PopulateShadow, f.policy.working_dir.clone());
    let error = execute(&f, &runner, CancellationToken::new())
        .await
        .unwrap_err();
    assert_eq!(error.exit_code(), 125);
    assert_eq!(
        std::fs::read(target.join("host-data")).unwrap(),
        b"legitimate"
    );
    assert!(!target.join("guest-data").exists());
    let quarantine = f.host.app_root.join("sandbox/apple-custody/quarantine");
    assert!(std::fs::read_dir(quarantine).unwrap().any(|entry| {
        std::fs::read(entry.unwrap().path().join("entry-0")).is_ok_and(|data| data == b"untrusted")
    }));
}
