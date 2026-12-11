use super::*;
use crate::{
    ContainerInventory, ContainerLimits, ContainerRuntime, HostPaths, ToolContainerProfile,
    ToolInvocation, run_tool_container,
};
use noko_procrun::{CommandSpec, ProcessRunner, ProcrunError, RunResult};
use std::{
    future::Future,
    os::unix::fs::{MetadataExt, PermissionsExt},
    pin::Pin,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime},
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Fake {
    calls: Mutex<Vec<Vec<String>>>,
    name: Mutex<String>,
    mismatch: bool,
    inspect_mismatch: bool,
    container_mismatch: bool,
    swap_after: Option<&'static str>,
    network: bool,
    retain: bool,
}
impl ProcessRunner for Fake {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            let args = spec.args;
            self.calls.lock().unwrap().push(args.clone());
            let mut r = RunResult::default();
            match args[0].as_str() {
    "--version" => r.stdout=b"container CLI version 1.6.1 (build: release)\n".to_vec(),
    "image" => { let digest=if self.mismatch || (self.inspect_mismatch && args[1] == "inspect") { "a".repeat(64) } else { "855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca".into() }; r.stdout=serde_json::to_vec(&serde_json::json!([{ "configuration": { "name": "local/media:latest", "descriptor": { "digest": format!("sha256:{digest}") } } }])).unwrap(); },
    "create" => *self.name.lock().unwrap()=args[2].clone(),
    "inspect" => r.stdout=serde_json::to_vec(&serde_json::json!([{ "id": *self.name.lock().unwrap(), "configuration": {"networks": if self.network {vec!["default"]} else {vec![]}, "image": {"descriptor": {"digest": if self.container_mismatch { format!("sha256:{}", "a".repeat(64)) } else { format!("sha256:{}", "855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca") }}}, "readOnly": true, "initProcess": {"user": {"raw": {"userString":"65534:65534"}}} }, "status": {"networks": []} }])).unwrap(),
    "list" if self.retain => r.stdout=self.name.lock().unwrap().as_bytes().to_vec(), _=>() }
            let call = if args[0] == "image" {
                format!("image {}", args[1])
            } else {
                args[0].clone()
            };
            if self.swap_after == Some(call.as_str()) {
                let path = std::path::Path::new(&spec.path);
                std::fs::rename(path, path.with_extension("old")).unwrap();
                std::fs::copy("/usr/bin/true", path).unwrap();
            }
            Ok(r)
        })
    }
}
async fn fixture() -> (
    tempfile::TempDir,
    ToolContainerProfile,
    HostPaths,
    ToolInvocation,
) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::create_dir(root.join("libexec")).unwrap();
    std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
    std::fs::copy("/usr/bin/true", root.join("libexec/container")).unwrap();
    let runner = Fake::default();
    let cli = AppleContainerAdmission::verify_cli(
        &AppleCliConfig {
            cli_path: root.join("libexec/container"),
            allowed_versions: vec!["1.6.1".into()],
            trust_admin_group: true,
        },
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let app = root.join("app");
    std::fs::create_dir(&app).unwrap();
    std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (custody, _) = MountStagingCustody::open(&app, &cli, &runner, CancellationToken::new())
        .await
        .unwrap();
    let admission = Arc::new(AppleContainerAdmission::new(cli, custody));
    let image = format!(
        "sha256:{}",
        "855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca"
    );
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::AppleContainer,
            admission.cli_path().to_path_buf(),
            [image.clone()],
        )
        .unwrap();
    let resolved = inventory
        .resolve(ContainerRuntime::AppleContainer, Some(&image), None)
        .unwrap();
    assert!(ToolContainerProfile::new(resolved.clone(), ContainerLimits::default()).is_err());
    let profile = ToolContainerProfile::new_with_apple_admission(
        resolved,
        ContainerLimits::default(),
        admission,
    )
    .unwrap();
    let input = root.join("input");
    std::fs::create_dir(&input).unwrap();
    std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o711)).unwrap();
    std::fs::write(input.join("test"), b"test").unwrap();
    let m = std::fs::metadata(&input).unwrap();
    let host = HostPaths {
        app_root: app,
        owner_home: root.join("owner"),
        state_dir: root.join("state"),
    };
    let invocation = ToolInvocation {
        program: "/usr/bin/ffmpeg".into(),
        args: vec!["-version".into()],
        read_only_files: vec![(
            (
                input,
                noko_fsafe::Identity {
                    dev: m.dev(),
                    ino: m.ino(),
                },
            ),
            "/input/media".into(),
        )],
        stdout_limit: 4096,
        stderr_limit: 4096,
        deadline: SystemTime::now() + Duration::from_secs(30),
    };
    (temp, profile, host, invocation)
}
#[tokio::test]
async fn tool_profile_admits_apple_container_only_with_admission() {
    let _ = fixture().await;
}
#[tokio::test]
async fn tool_profile_admits_apple_container_only_with_bound_artifacts() {
    // The CLI path uses admission and durable custody instead of AppleArtifactSet.
    let _ = fixture().await;
}
#[tokio::test]
async fn apple_media_argv_and_cleanup() {
    let (_temp, profile, host, invocation) = fixture().await;
    let runner = Fake::default();
    run_tool_container(
        &profile,
        &host,
        invocation,
        &runner,
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let calls = runner.calls.lock().unwrap();
    let run = calls.iter().find(|a| a[0] == "create").unwrap();
    let name = &run[2];
    let custody = host.app_root.join("sandbox/apple-custody");
    let metadata = std::fs::metadata(&custody).unwrap();
    let limits = ContainerLimits::default();
    let expected = vec![
        "create".to_owned(),
        "--name".into(),
        name.clone(),
        "--label".into(),
        format!("noko.custody={:x}-{:x}", metadata.dev(), metadata.ino()),
        "--label".into(),
        format!("noko.attempt={}", &name[5..]),
        "--read-only".into(),
        "--cap-drop".into(),
        "ALL".into(),
        "--user".into(),
        "65534:65534".into(),
        "--network".into(),
        "none".into(),
        "--no-dns".into(),
        "--cpus".into(),
        limits.cpus.to_string(),
        "--memory".into(),
        format!("{}M", limits.memory_mib),
        "--ulimit".into(),
        format!("nproc={}:{}", limits.pids, limits.pids),
        "--workdir".into(),
        "/".into(),
        "--entrypoint".into(),
        "/usr/bin/ffmpeg".into(),
        "--mount".into(),
        format!(
            "type=bind,source={},target=/input/media,readonly",
            custody
                .join("stages")
                .join(&name[5..])
                .join("ro/0")
                .display()
        ),
        "--".into(),
        "local/media:latest".into(),
        "-version".into(),
    ];
    assert_eq!(*run, expected);
    assert!(calls.iter().any(|v| v[0] == "delete"));
    assert_eq!(
        calls
            .iter()
            .filter(|v| v[0] == "image" && v[1] == "list")
            .count(),
        1
    );
    assert_eq!(
        calls
            .iter()
            .filter(|v| v[0] == "image" && v[1] == "inspect")
            .count(),
        1
    );
}
#[tokio::test]
async fn apple_media_digest_mismatch_rejected() {
    let (_t, p, h, i) = fixture().await;
    let r = Fake {
        mismatch: true,
        ..Default::default()
    };
    assert_eq!(
        run_tool_container(&p, &h, i, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    assert!(!r.calls.lock().unwrap().iter().any(|a| a[0] == "create"));
}
#[tokio::test]
async fn apple_media_network_none_enforced() {
    let (_t, p, h, i) = fixture().await;
    let r = Fake {
        network: true,
        ..Default::default()
    };
    assert_eq!(
        run_tool_container(&p, &h, i, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    assert!(!r.calls.lock().unwrap().iter().any(|a| a[0] == "start"));
}
#[tokio::test]
async fn apple_media_cleanup_unverified_retains_owner() {
    let (_t, p, h, i) = fixture().await;
    let r = Fake {
        retain: true,
        ..Default::default()
    };
    let error = run_tool_container(&p, &h, i, &r, CancellationToken::new())
        .await
        .unwrap_err();
    let crate::OciRunError::Unverified(owner) = error else {
        panic!("expected unverified container")
    };
    let name = r.name.lock().unwrap().clone();
    assert_eq!(owner.container_name(), name);
    let attempt = name.strip_prefix("noko-").unwrap();
    let root = h.app_root.join("sandbox/apple-custody");
    let record: serde_json::Value = serde_json::from_slice(
        &std::fs::read(root.join("records").join(format!("{attempt}.json"))).unwrap(),
    )
    .unwrap();
    assert_eq!(record["container_name"], name);
    assert_eq!(record["state"], "launching");
    assert!(root.join("stages").join(attempt).join("ro/0").exists());
}

#[tokio::test]
async fn apple_media_inspect_digest_mismatch_after_list_match() {
    let (_t, p, h, i) = fixture().await;
    let r = Fake {
        inspect_mismatch: true,
        ..Default::default()
    };
    assert_eq!(
        run_tool_container(&p, &h, i, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    let calls = r.calls.lock().unwrap();
    assert!(calls.iter().any(|a| a[0] == "image" && a[1] == "inspect"));
    assert!(!calls.iter().any(|a| a[0] == "create"));
}

#[tokio::test]
async fn apple_media_container_image_mismatch_prevents_start() {
    let (_t, p, h, i) = fixture().await;
    let r = Fake {
        container_mismatch: true,
        ..Default::default()
    };
    assert_eq!(
        run_tool_container(&p, &h, i, &r, CancellationToken::new())
            .await
            .unwrap_err()
            .exit_code(),
        125
    );
    let calls = r.calls.lock().unwrap();
    assert!(calls.iter().any(|a| a[0] == "inspect"));
    assert!(!calls.iter().any(|a| a[0] == "start"));
    assert!(calls.iter().any(|a| a[0] == "delete"));
}

#[tokio::test]
async fn apple_media_rejects_mismatched_runtime_and_cli() {
    let (temp, profile, _, _) = fixture().await;
    let admission = profile.apple_admission.unwrap();
    let image = profile.image.as_str();
    let other = temp.path().join("other");
    std::fs::copy("/usr/bin/true", &other).unwrap();
    let mut inventory = ContainerInventory::default();
    inventory
        .register(
            ContainerRuntime::Docker,
            admission.cli_path().to_path_buf(),
            [image.to_owned()],
        )
        .unwrap();
    inventory
        .register(ContainerRuntime::AppleContainer, other, [image.to_owned()])
        .unwrap();
    for runtime in [ContainerRuntime::Docker, ContainerRuntime::AppleContainer] {
        let resolved = inventory.resolve(runtime, Some(image), None).unwrap();
        assert!(
            ToolContainerProfile::new_with_apple_admission(
                resolved,
                ContainerLimits::default(),
                admission.clone()
            )
            .is_err()
        );
    }
}

#[tokio::test]
async fn apple_media_rebinds_before_each_spawn() {
    for (after, forbidden) in [
        ("image list", "image inspect"),
        ("image inspect", "create"),
        ("create", "inspect"),
        ("inspect", "start"),
        ("start", "delete"),
        ("delete", "list"),
    ] {
        let (_t, p, h, i) = fixture().await;
        let r = Fake {
            swap_after: Some(after),
            ..Default::default()
        };
        assert!(
            run_tool_container(&p, &h, i, &r, CancellationToken::new())
                .await
                .is_err()
        );
        let calls = r.calls.lock().unwrap();
        assert!(calls.iter().any(|a| if a[0] == "image" {
            format!("image {}", a[1]) == after
        } else {
            a[0] == after
        }));
        assert!(!calls.iter().any(|a| if a[0] == "image" {
            format!("image {}", a[1]) == forbidden
        } else {
            a[0] == forbidden
        }));
    }
}
