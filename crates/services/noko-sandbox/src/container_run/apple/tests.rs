use super::cli::{directory_owner_mode, version_line};

#[test]
fn image_digest_matches_live_fixture() {
    let fixture = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/apple/image-inspect.json"
    ));
    assert_eq!(
        super::launch::image_digest(fixture).as_deref(),
        Some("855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca")
    );
    assert!(super::launch::image_digest(b"[]").is_none());
}

#[test]
fn image_path_preserves_selected_image_default_and_rejects_ambiguous_values() {
    let arch = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "amd64",
        _ => return,
    };
    let image = |env: serde_json::Value| {
        serde_json::to_vec(&serde_json::json!([{
            "variants": [{"platform": {"os": "linux", "architecture": arch},
                          "config": {"config": {"Env": env}}}]
        }]))
        .unwrap()
    };
    assert_eq!(
        super::launch::image_path(&image(serde_json::json!(["PATH=/custom/bin:/bin"]))),
        Some("/custom/bin:/bin".into())
    );
    assert!(super::launch::image_path(&image(serde_json::json!(["PATH=/a", "PATH=/b"]))).is_none());
    assert!(super::launch::image_path(&image(serde_json::json!(["PATH=/a\nEVIL=x"]))).is_none());
}

#[test]
fn owner_must_be_root_or_current_uid() {
    assert!(directory_owner_mode(0, 0, 0o755, 501, false));
    assert!(directory_owner_mode(501, 20, 0o755, 501, false));
    assert!(!directory_owner_mode(502, 80, 0o755, 501, true));
    assert!(!directory_owner_mode(501, 80, 0o775, 501, false));
    assert!(directory_owner_mode(501, 80, 0o775, 501, true));
    assert!(!directory_owner_mode(501, 20, 0o775, 501, true));
    assert!(!directory_owner_mode(501, 80, 0o777, 501, true));
}

#[test]
fn version_line_parser() {
    assert_eq!(
        version_line(b"container CLI version 1.6.1 (build: release, commit: unspeci)\n"),
        Some("1.6.1")
    );
    for bad in [
        &b"container CLI version 1.6 (build: release)\n"[..],
        &b"container CLI version 1.6.1 (build: release)\nextra\n"[..],
        &b"container CLI version 1.6.1 (build: x)y)\n"[..],
        &b"container version 1.6.1\n"[..],
    ] {
        assert_eq!(version_line(bad), None);
    }
}

#[test]
fn mount_option_injection_rejected() {
    use super::stage::mount_option_valid;
    use std::path::Path;
    assert!(mount_option_valid(Path::new("/safe/path")));
    for path in ["/unsafe,a", "/unsafe=a", "/unsafe:a", "/unsafe\npath"] {
        assert!(!mount_option_valid(Path::new(path)));
    }
}

#[tokio::test]
async fn reserve_records_before_stage_and_retires() {
    use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
    use std::{future::Future, pin::Pin};
    use tokio_util::sync::CancellationToken;
    struct Runner;
    impl ProcessRunner for Runner {
        fn run<'a>(
            &'a self,
            _: CommandSpec,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
            Box::pin(async {
                Ok(RunResult {
                    stdout: b"container CLI version 1.6.1 (build: release)\n".to_vec(),
                    exit_code: 0,
                    ..RunResult::default()
                })
            })
        }
    }
    let installation = tempfile::tempdir().unwrap();
    let root = installation.path().canonicalize().unwrap();
    std::fs::create_dir(root.join("libexec")).unwrap();
    std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
    std::fs::copy("/usr/bin/true", root.join("libexec/container")).unwrap();
    let config = super::AppleCliConfig {
        cli_path: root.join("libexec/container"),
        allowed_versions: vec!["1.6.1".into()],
        trust_admin_group: true,
    };
    let cli =
        super::AppleContainerAdmission::verify_cli(&config, &Runner, CancellationToken::new())
            .await
            .unwrap();
    let app = tempfile::tempdir().unwrap();
    let (custody, _) = super::MountStagingCustody::open(
        &app.path().canonicalize().unwrap(),
        &cli,
        &Runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let attempt = custody.reserve().unwrap();
    let base = app.path().join("sandbox/apple-custody");
    assert!(
        base.join("records")
            .join(format!("{}.json", attempt.attempt))
            .exists()
    );
    assert!(base.join("stages").join(&attempt.attempt).exists());
    let id = attempt.attempt.clone();
    attempt.retire().unwrap();
    assert!(!base.join("records").join(format!("{id}.json")).exists());
    assert!(!base.join("stages").join(id).exists());
}
