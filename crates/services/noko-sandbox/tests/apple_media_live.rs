//! Opt-in live FFmpeg execution through the Apple Container tool lifecycle.

#![forbid(unsafe_code)]

#[cfg(target_os = "macos")]
#[tokio::test]
#[ignore = "requires an explicitly configured Apple Container runtime"]
async fn live_apple_media_ffmpeg() {
    use noko_procrun::SystemProcessRunner;
    use noko_sandbox::{
        AppleCliConfig, AppleContainerAdmission, ContainerInventory, ContainerLimits,
        ContainerRegistry, ContainerRuntime, ContainerSelection, ContainerTarget,
        DefaultContainerOverrides, HostPaths, MountStagingCustody, ToolContainerProfile,
        ToolInvocation, inspect_tool_container, run_tool_container,
    };
    use std::{
        os::unix::fs::{MetadataExt, PermissionsExt},
        path::PathBuf,
        sync::Arc,
        time::{Duration, SystemTime},
    };
    use tokio_util::sync::CancellationToken;

    if std::env::var("NOKO_LIVE_APPLE_CONTAINER").as_deref() != Ok("1") {
        println!("SKIPPED: NOKO_LIVE_APPLE_CONTAINER is not set");
        return;
    }
    let image = std::env::var("NOKO_LIVE_APPLE_MEDIA_IMAGE").unwrap_or_else(|_| {
        "sha256:9676e13a90d97b3023ebaa6e4d5ed69e761daa956dc425794bb4d10641703ae4".into()
    });
    let cli_path = std::env::var_os("NOKO_LIVE_APPLE_CLI")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/opt/homebrew/opt/container/libexec/container"))
        .canonicalize()
        .unwrap();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let app = root.join("app");
    let input = root.join("input");
    std::fs::create_dir(&app).unwrap();
    std::fs::create_dir(&input).unwrap();
    std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o711)).unwrap();
    std::fs::copy(
        concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../noko-server/tests/fixtures/media/synthetic-av.mkv"
        ),
        input.join("synthetic-av.mkv"),
    )
    .unwrap();
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let config_path = root.join("config.toml");
    let mut config_file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&config_path)
        .unwrap();
    write!(config_file, "[sandbox.apple_container]\ncli_path = {}\nallowed_versions = ['1.6.1']\ntrust_admin_group = {}\n", serde_json::to_string(&cli_path.to_string_lossy()).unwrap(), std::env::var("NOKO_LIVE_APPLE_TRUST_ADMIN_GROUP").as_deref() == Ok("1")).unwrap();
    drop(config_file);
    let parsed: toml::Value = std::fs::read_to_string(config_path)
        .unwrap()
        .parse()
        .unwrap();
    let apple = &parsed["sandbox"]["apple_container"];
    let config = AppleCliConfig {
        cli_path: apple["cli_path"].as_str().unwrap().into(),
        allowed_versions: apple["allowed_versions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_owned())
            .collect(),
        trust_admin_group: apple["trust_admin_group"].as_bool().unwrap(),
    };
    let runner = SystemProcessRunner;
    let cli = AppleContainerAdmission::verify_cli(&config, &runner, CancellationToken::new())
        .await
        .unwrap();
    let (custody, _) = MountStagingCustody::open(&app, &cli, &runner, CancellationToken::new())
        .await
        .unwrap();
    let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            cli_path.clone(),
            [image.clone()],
        )
        .unwrap();
    let resolved = ContainerRegistry::default()
        .resolve(
            &ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime: ContainerRuntime::AppleContainer,
                image: Some(image.clone()),
                runner_path: Some(cli_path),
            }),
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .unwrap();
    let profile = ToolContainerProfile::new_with_apple_admission(
        resolved,
        ContainerLimits::default(),
        admission,
    )
    .unwrap();
    let host = HostPaths {
        app_root: app.clone(),
        owner_home: root.clone(),
        state_dir: root,
    };
    let deadline = SystemTime::now() + Duration::from_secs(120);
    let actual =
        inspect_tool_container(&profile, &host, &runner, CancellationToken::new(), deadline)
            .await
            .unwrap();
    assert_eq!(actual, image);
    let metadata = std::fs::metadata(&input).unwrap();
    let invocation = ToolInvocation {
        program: "/usr/bin/ffmpeg".into(),
        args: vec![
            "-v".into(),
            "error".into(),
            "-i".into(),
            "/input/media/synthetic-av.mkv".into(),
            "-t".into(),
            "0.1".into(),
            "-f".into(),
            "mp3".into(),
            "-acodec".into(),
            "libmp3lame".into(),
            "pipe:1".into(),
        ],
        read_only_files: vec![(
            (
                input,
                noko_fsafe::Identity {
                    dev: metadata.dev(),
                    ino: metadata.ino(),
                },
            ),
            "/input/media".into(),
        )],
        stdout_limit: 1_000_000,
        stderr_limit: 100_000,
        deadline,
    };
    let result = run_tool_container(
        &profile,
        &host,
        invocation,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert_eq!(
        result.exit_code,
        0,
        "ffmpeg stderr: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(!result.stdout.is_empty());
    for name in ["records", "stages"] {
        assert!(
            std::fs::read_dir(app.join("sandbox/apple-custody").join(name))
                .unwrap()
                .next()
                .is_none()
        );
    }
}
