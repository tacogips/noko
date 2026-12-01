use super::*;
use noko_adapter::command_result::CommandLifecycle;
use noko_procrun::{ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof};
use noko_sandbox::AdmissionPool;
use std::{future::Future, os::unix::fs::symlink, pin::Pin};

struct Fake(&'static str);
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert_eq!(spec.path, Path::new(SAY));
            assert_eq!(spec.args[0], "-o");
            assert_eq!(
                &spec.args[2..],
                [
                    "--file-format=WAVE",
                    "--data-format=LEI16@22050",
                    "--voice=Fred",
                    "-f",
                    "-"
                ]
            );
            assert!(spec.extra_files.is_empty());
            assert!(!spec.inherit_env);
            assert_eq!(spec.stdin.as_deref(), Some(b"synthetic".as_slice()));
            assert_eq!(spec.termination, TerminationProfile::KillGroupAlways);
            let output = Path::new(&spec.args[1]);
            let stage = output.parent().unwrap();
            let mut bytes = vec![0; 64];
            bytes[..4].copy_from_slice(b"RIFF");
            bytes[8..12].copy_from_slice(b"WAVE");
            match self.0 {
                "missing" => (),
                "extra" => {
                    std::fs::write(output, &bytes).unwrap();
                    std::fs::write(stage.join("extra"), b"x").unwrap();
                }
                "symlink" => {
                    symlink(stage.parent().unwrap().join("sentinel"), output).unwrap();
                }
                "hardlink" => {
                    std::fs::hard_link(stage.parent().unwrap().join("sentinel"), output).unwrap();
                }
                "oversize" => {
                    std::fs::File::create(output)
                        .unwrap()
                        .set_len(LIMIT + 1)
                        .unwrap();
                }
                "replacement" => {
                    std::fs::rename(stage, stage.with_extension("moved")).unwrap();
                    std::fs::create_dir(stage).unwrap();
                    std::fs::write(output, &bytes).unwrap();
                }
                _ => std::fs::write(output, &bytes).unwrap(),
            }
            if self.0 == "cancelled" {
                cancel.cancel();
            }
            ProcessReport {
                result: if self.0 == "unverified" {
                    Err(ProcrunError::Cancelled)
                } else {
                    Ok(RunResult::default())
                },
                shutdown: if self.0 == "unverified" {
                    ShutdownProof::Unverified
                } else {
                    ShutdownProof::ConfirmedStopped
                },
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn custody_cases() {
    for mode in [
        "ok",
        "missing",
        "extra",
        "symlink",
        "hardlink",
        "oversize",
        "replacement",
        "unverified",
        "cancelled",
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = Arc::new(Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap());
        std::fs::write(temp.path().join("sentinel"), b"sentinel").unwrap();
        let ports = Ports {
            runner: Arc::new(Fake(mode)),
            pool: Arc::new(
                AdmissionPool::new(
                    &temp.path().join("pool"),
                    1,
                    Duration::from_secs(5),
                    Duration::ZERO,
                )
                .unwrap(),
            ),
            lifecycle: Arc::new(CommandLifecycle::default()),
            apple: Some(AppleSay::admit().unwrap()),
            command_executable: None,
        };
        let result = synthesize(
            "synthetic",
            Some("Fred"),
            root.clone(),
            &ports,
            Duration::from_secs(3),
            &CancellationToken::new(),
        )
        .await;
        assert_eq!(result.is_ok(), mode == "ok", "{mode}");
        assert_eq!(
            std::fs::read(temp.path().join("sentinel")).unwrap(),
            b"sentinel"
        );
        let stages: Vec<_> = root
            .names_at("")
            .unwrap()
            .into_iter()
            .filter(|name| name.starts_with(".tts-stage-"))
            .collect();
        if mode == "replacement" || mode == "unverified" {
            assert!(!stages.is_empty(), "{mode}");
        } else {
            assert!(stages.is_empty(), "{mode}: {stages:?}");
        }
        assert_eq!(ports.lifecycle.teardown_verified(), mode != "unverified");
    }
}

#[test]
fn system_binary_trust() {
    let id = verify_system_binary(Path::new(SAY), None).unwrap();
    assert!(
        verify_system_binary(
            Path::new(SAY),
            Some(Identity {
                dev: id.dev,
                ino: id.ino + 1
            })
        )
        .is_err()
    );
    let temp = tempfile::tempdir().unwrap();
    let copy = temp.path().join("say");
    std::fs::copy(SAY, &copy).unwrap();
    assert!(verify_system_binary(&copy, None).is_err());
}

#[tokio::test]
async fn invalid_voice_and_cancellation_rejected_before_spawn() {
    let temp = tempfile::tempdir().unwrap();
    let root = Arc::new(Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap());
    let ports = Ports {
        runner: Arc::new(Fake("panic_if_called")),
        pool: Arc::new(
            AdmissionPool::new(
                &temp.path().join("pool"),
                1,
                Duration::from_secs(5),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        lifecycle: Arc::new(CommandLifecycle::default()),
        apple: Some(AppleSay::admit().unwrap()),
        command_executable: None,
    };
    for voice in ["", "-ofoo", "?", &"a".repeat(65)] {
        assert!(
            synthesize(
                "synthetic",
                Some(voice),
                root.clone(),
                &ports,
                Duration::from_secs(3),
                &CancellationToken::new()
            )
            .await
            .is_err()
        );
    }
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(
        synthesize(
            "synthetic",
            Some("Fred"),
            root.clone(),
            &ports,
            Duration::from_secs(3),
            &cancel
        )
        .await
        .is_err()
    );
    assert!(
        !root
            .names_at("")
            .unwrap()
            .iter()
            .any(|s| s.starts_with(".tts-stage-"))
    );
}

#[test]
fn writable_ancestor_rejected() {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let unsafe_dir = temp.path().join("unsafe");
    std::fs::create_dir(&unsafe_dir).unwrap();
    std::fs::set_permissions(&unsafe_dir, std::fs::Permissions::from_mode(0o777)).unwrap();
    let root_path = unsafe_dir.join("root");
    std::fs::create_dir(&root_path).unwrap();
    let root = Arc::new(Root::open(&root_path.canonicalize().unwrap(), true, None).unwrap());
    assert!(AppleStage::create(root.clone()).is_err());
    assert!(root.names_at("").unwrap().is_empty());
}
