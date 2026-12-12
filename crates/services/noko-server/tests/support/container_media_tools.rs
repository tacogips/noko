#![forbid(unsafe_code)]

//! Opt-in tests against an already loaded, immutable local media image.
use super::*;
use crate::builtin_execution::media::{
    MediaToolGrant, container::OciMediaRunner, ffmpeg, stage::InputMount,
};
use noko_sandbox::{
    ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime, ContainerSelection,
    ContainerTarget, DefaultContainerOverrides, HostPaths, ToolContainerProfile,
};
use std::{
    future::Future,
    os::unix::fs::{MetadataExt, PermissionsExt},
    pin::Pin,
    process::Command,
    sync::Mutex,
};

struct RecordingRunner {
    calls: Mutex<Vec<Vec<String>>>,
    other_image: Option<String>,
    pinned_image: String,
    run_started: tokio::sync::Notify,
    cancelled: std::sync::atomic::AtomicBool,
    slow_input: std::sync::atomic::AtomicBool,
}
impl RecordingRunner {
    fn prepare(&self, mut spec: noko_procrun::CommandSpec) -> noko_procrun::CommandSpec {
        if self.slow_input.load(std::sync::atomic::Ordering::SeqCst)
            && spec.args.iter().any(|arg| arg == "run")
        {
            let index = spec
                .args
                .iter()
                .position(|arg| arg == "-i")
                .expect("FFmpeg input argument");
            spec.args.insert(index, "-re".into());
        }
        self.calls.lock().unwrap().push(spec.args.clone());
        if spec
            .args
            .windows(2)
            .any(|args| args == ["image", "inspect"])
            && let Some(other) = &self.other_image
        {
            let inspected = spec.args.last_mut().expect("image inspect argument");
            assert_eq!(
                inspected, &self.pinned_image,
                "unexpected image inspect arguments"
            );
            *inspected = other.clone();
        }
        if std::env::var("NOKO_MEDIA_SMOKE_RUNTIME").as_deref() == Ok("podman") {
            for key in ["HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] {
                if let Ok(value) = std::env::var(key) {
                    spec.env.retain(|(name, _)| name != key);
                    spec.env.push((key.into(), value));
                }
            }
        }
        spec
    }
}
impl noko_procrun::ProcessRunner for RecordingRunner {
    fn run<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>>
                + Send
                + 'a,
        >,
    > {
        let spec = self.prepare(spec);
        let args = spec.args.clone();
        if args.iter().any(|arg| arg == "run") {
            self.run_started.notify_one();
        }
        Box::pin(async move {
            let result =
                noko_procrun::ProcessRunner::run(&noko_procrun::SystemProcessRunner, spec, cancel)
                    .await;
            if matches!(result, Err(noko_procrun::ProcrunError::Cancelled)) {
                self.cancelled
                    .store(true, std::sync::atomic::Ordering::SeqCst);
            }
            match &result {
                Ok(output) if output.exit_code != 0 || output.truncated => eprintln!(
                    "engine {args:?}: exit={} truncated={} stderr={}",
                    output.exit_code,
                    output.truncated,
                    String::from_utf8_lossy(&output.stderr)
                ),
                Err(error) => eprintln!("engine {args:?}: {error:?}"),
                Ok(output) if args.iter().any(|arg| arg == "info" || arg == "inspect") => {
                    eprintln!(
                        "engine {args:?}: {}",
                        String::from_utf8_lossy(&output.stdout)
                    )
                }
                Ok(_) => {}
            }
            result
        })
    }
    fn run_with_owner<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        cancel: CancellationToken,
        observer: Arc<dyn Fn(noko_procrun::UnverifiedProcess) + Send + Sync>,
    ) -> Pin<Box<dyn Future<Output = noko_procrun::ProcessReport> + Send + 'a>> {
        let spec = self.prepare(spec);
        let args = spec.args.clone();
        if args.iter().any(|arg| arg == "run") {
            self.run_started.notify_one();
        }
        Box::pin(async move {
            let report = noko_procrun::ProcessRunner::run_with_owner(
                &noko_procrun::SystemProcessRunner,
                spec,
                cancel,
                observer,
            )
            .await;
            match &report.result {
                Ok(output) => eprintln!(
                    "engine {args:?}: exit={} stdout_bytes={} stderr_bytes={} truncated={}",
                    output.exit_code,
                    output.stdout.len(),
                    output.stderr.len(),
                    output.truncated
                ),
                Err(error) => eprintln!("engine {args:?}: {error:?}"),
            }
            if matches!(report.result, Err(noko_procrun::ProcrunError::Cancelled)) {
                self.cancelled
                    .store(true, std::sync::atomic::Ordering::SeqCst);
            }
            report
        })
    }
}

struct Smoke {
    _temp: tempfile::TempDir,
    root: PathBuf,
    parent: Arc<Root>,
    runner: Arc<dyn super::super::container::MediaContainerRunner>,
    profile: ToolProfile,
    engine: PathBuf,
    calls: Arc<RecordingRunner>,
    mount_dirs: Mutex<Vec<tempfile::TempDir>>,
}

impl Smoke {
    fn new(image_override: Option<String>) -> Self {
        let runtime = match std::env::var("NOKO_MEDIA_SMOKE_RUNTIME")
            .expect("NOKO_MEDIA_SMOKE_RUNTIME")
            .as_str()
        {
            "podman" => ContainerRuntime::Podman,
            "docker" => ContainerRuntime::Docker,
            _ => panic!("runtime must be podman or docker"),
        };
        let engine = PathBuf::from(
            std::env::var_os("NOKO_MEDIA_SMOKE_RUNNER").expect("NOKO_MEDIA_SMOKE_RUNNER"),
        );
        assert!(engine.is_absolute());
        let image = std::env::var("NOKO_MEDIA_SMOKE_IMAGE").expect("NOKO_MEDIA_SMOKE_IMAGE");
        let temp = tempfile::tempdir_in("/tmp").unwrap();
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = temp.path().canonicalize().unwrap();
        let state = root.join("state");
        std::fs::create_dir(&state).unwrap();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(runtime, engine.clone(), [image.clone()])
            .unwrap();
        let resolved = ContainerRegistry::default()
            .resolve(
                &ContainerSelection::Concrete(ContainerTarget::Runtime {
                    runtime,
                    image: Some(image.clone()),
                    runner_path: Some(engine.clone()),
                }),
                &DefaultContainerOverrides::default(),
                &inventory,
            )
            .unwrap();
        let grant = MediaToolGrant {
            profile: ToolContainerProfile::new(
                resolved,
                ContainerLimits {
                    minimum_free_mib: if image_override.is_some() { 2 } else { 1 },
                    ..Default::default()
                },
            )
            .unwrap()
            .with_cgroup_manager(if runtime == ContainerRuntime::Podman {
                Some(noko_sandbox::CgroupManager::Cgroupfs)
            } else {
                None
            })
            .unwrap()
            .with_docker_host(if runtime == ContainerRuntime::Docker {
                std::env::var("DOCKER_HOST").ok()
            } else {
                None
            })
            .unwrap(),
            host: HostPaths {
                app_root: root.clone(),
                owner_home: root.clone(),
                state_dir: state,
            },
            ffmpeg: "/usr/bin/ffmpeg".into(),
            ffprobe: "/usr/bin/ffprobe".into(),
        };
        let profile = ToolProfile::new(&grant).unwrap();
        let calls = Arc::new(RecordingRunner {
            calls: Mutex::new(Vec::new()),
            other_image: image_override,
            pinned_image: image,
            run_started: tokio::sync::Notify::new(),
            cancelled: std::sync::atomic::AtomicBool::new(false),
            slow_input: std::sync::atomic::AtomicBool::new(false),
        });
        let runner: Arc<dyn super::super::container::MediaContainerRunner> =
            Arc::new(OciMediaRunner::new(&grant, calls.clone()));
        let parent = Arc::new(Root::open(&root, true, None).unwrap());
        Self {
            _temp: temp,
            root,
            parent,
            runner,
            profile,
            engine,
            calls,
            mount_dirs: Mutex::new(Vec::new()),
        }
    }
    async fn admit(&self) -> Result<Arc<AdmittedTools>, AdapterError> {
        self.profile
            .admit(AdmissionContext {
                parent: self.parent.clone(),
                parent_path: &self.root,
                runner: &self.runner,
                timeout: Duration::from_secs(120),
                cancel: &CancellationToken::new(),
            })
            .await
    }
    fn containers(&self) -> String {
        let output = Command::new(&self.engine)
            .args([
                "ps",
                "-a",
                "--filter",
                "name=noko-oci-",
                "--format",
                "{{.ID}}",
            ])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "engine ps failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    }
    fn assert_clean(&self) {
        assert!(self.containers().trim().is_empty(), "container remains");
    }
}

fn mount(smoke: &Smoke, path: PathBuf) -> InputMount {
    let directory = tempfile::tempdir_in(&smoke.root).unwrap();
    let input = directory.path().join("input");
    std::fs::copy(path, &input).unwrap();
    std::fs::set_permissions(&input, std::fs::Permissions::from_mode(0o444)).unwrap();
    std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o711)).unwrap();
    let path = directory.path().canonicalize().unwrap();
    let metadata = std::fs::metadata(&path).unwrap();
    smoke.mount_dirs.lock().unwrap().push(directory);
    InputMount {
        path,
        identity: Identity {
            dev: metadata.dev(),
            ino: metadata.ino(),
        },
    }
}
async fn run(
    smoke: &Smoke,
    tool: &AdmittedTool,
    stage: Arc<SelfTestStage>,
    input: InputMount,
    operation: ffmpeg::Operation,
    cancel: &CancellationToken,
) -> Result<noko_procrun::RunResult, ffmpeg::RunError> {
    ffmpeg::run_frame(ffmpeg::Execution {
        tool,
        runner: &smoke.runner,
        custody: stage,
        cancel,
        deadline: tokio::time::Instant::now() + Duration::from_secs(120),
        timeout: Duration::from_secs(120),
        input,
        operation,
    })
    .await
}
fn ok(result: Result<noko_procrun::RunResult, ffmpeg::RunError>) -> noko_procrun::RunResult {
    let result = match result {
        Ok(result) => result,
        Err(ffmpeg::RunError::Unsafe(error)) => panic!("media operation unsafe: {error:?}"),
        Err(ffmpeg::RunError::ProcessExit) => panic!("media operation failed: ProcessExit"),
        Err(ffmpeg::RunError::Cancelled) => panic!("media operation cancelled"),
    };
    assert_eq!(result.survivors, 0);
    result
}
fn mp3(bytes: &[u8]) -> bool {
    (101..=256 * 1024).contains(&bytes.len())
        && (bytes.starts_with(b"ID3") || (bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0))
}

#[tokio::test]
#[ignore = "requires a Linux container engine with the Noko media image"]
async fn container_media_tools_smoke() {
    let smoke = Smoke::new(None);
    let tools = smoke.admit().await.expect("real image admission");
    let stage = Arc::new(SelfTestStage::create(smoke.parent.clone(), &smoke.root).unwrap());
    let wav = smoke.root.join(&stage.name).join("input");
    let cancel = CancellationToken::new();
    let probe = ok(run(
        &smoke,
        &tools.ffprobe,
        stage.clone(),
        mount(&smoke, wav.clone()),
        ffmpeg::Operation::Probe,
        &cancel,
    )
    .await);
    assert!(probe.stdout.len() <= 64 * 1024);
    let value: serde_json::Value = serde_json::from_slice(&probe.stdout).expect("probe JSON");
    let duration: f64 = value["format"]["duration"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    assert!((0.24..=0.26).contains(&duration), "duration: {duration}");
    assert!(
        value["streams"]
            .as_array()
            .unwrap()
            .iter()
            .any(|stream| stream["codec_type"] == "audio")
    );
    let normalized = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, wav.clone()),
        ffmpeg::Operation::Normalize,
        &cancel,
    )
    .await);
    assert!(mp3(&normalized.stdout));
    let silence = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, wav.clone()),
        ffmpeg::Operation::SilencesConfigured {
            noise: -35.0,
            min_seconds: 0.05,
        },
        &cancel,
    )
    .await);
    assert!(silence.stderr.len() <= 64 * 1024);
    assert!(String::from_utf8_lossy(&silence.stderr).contains("silence_start"));
    for (start, duration) in [(0.0, 0.1), (0.1, 0.1)] {
        let cut = ok(run(
            &smoke,
            &tools.ffmpeg,
            stage.clone(),
            mount(&smoke, wav.clone()),
            ffmpeg::Operation::Cut { start, duration },
            &cancel,
        )
        .await);
        assert!(mp3(&cut.stdout));
        assert!(cut.stdout.len() <= 16 * 1024);
    }
    // A tone, a half-second silent gap, and a second tone exercise the detector.
    let mut gap = std::fs::read(&wav).unwrap()[..44].to_vec();
    let sample_count = 12_000u32;
    gap[4..8].copy_from_slice(&(36 + sample_count * 2).to_le_bytes());
    gap[40..44].copy_from_slice(&(sample_count * 2).to_le_bytes());
    for index in 0..sample_count {
        let sample: i16 = if (4_000..8_000).contains(&index) {
            0
        } else if index % 16 < 8 {
            12_000
        } else {
            -12_000
        };
        gap.extend_from_slice(&sample.to_le_bytes());
    }
    let gap_path = smoke.root.join("gap.wav");
    std::fs::write(&gap_path, gap).unwrap();
    std::fs::set_permissions(&gap_path, std::fs::Permissions::from_mode(0o444)).unwrap();
    let detected = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, gap_path),
        ffmpeg::Operation::SilencesConfigured {
            noise: -35.0,
            min_seconds: 0.2,
        },
        &cancel,
    )
    .await);
    assert!(detected.stderr.len() <= 64 * 1024);
    let detected = String::from_utf8_lossy(&detected.stderr);
    assert!(detected.contains("silence_start: 0.5"), "{detected}");
    assert!(detected.contains("silence_end:"), "{detected}");
    let cover = PathBuf::from(
        std::env::var_os("NOKO_MEDIA_SMOKE_COVER_MP3").expect("NOKO_MEDIA_SMOKE_COVER_MP3"),
    );
    let covered = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, cover),
        ffmpeg::Operation::SilencesConfigured {
            noise: -35.0,
            min_seconds: 0.5,
        },
        &cancel,
    )
    .await);
    assert!(covered.stderr.len() <= 64 * 1024);
    let covered = String::from_utf8_lossy(&covered.stderr);
    assert!(covered.contains("silence_start:"), "{covered}");
    let bytes = include_bytes!("../fixtures/media/synthetic-av.mkv");
    assert!(bytes.len() < 64 * 1024);
    let hash: String = ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let sums = include_str!("../fixtures/media/SHA256SUMS");
    assert!(
        sums.lines()
            .any(|line| line == format!("{hash}  synthetic-av.mkv"))
    );
    let video = smoke.root.join("video.mkv");
    std::fs::write(&video, bytes).unwrap();
    std::fs::set_permissions(&video, std::fs::Permissions::from_mode(0o444)).unwrap();
    let gray = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, video.clone()),
        ffmpeg::Operation::Gray {
            frames: 2,
            interval: 1.0,
        },
        &cancel,
    )
    .await);
    assert!(
        !gray.stdout.is_empty()
            && gray.stdout.len() <= 544
            && gray.stdout.len().is_multiple_of(272)
    );
    let jpeg = ok(run(
        &smoke,
        &tools.ffmpeg,
        stage.clone(),
        mount(&smoke, video),
        ffmpeg::Operation::Jpeg {
            timestamp: 0.5,
            width: 64,
            last_retry: false,
        },
        &cancel,
    )
    .await);
    assert!(
        (101..=1024 * 1024).contains(&jpeg.stdout.len())
            && jpeg.stdout.starts_with(&[0xff, 0xd8])
            && jpeg.stdout.ends_with(&[0xff, 0xd9])
    );
    drop(stage);
    smoke.assert_clean();
}

#[tokio::test]
#[ignore = "requires a Linux container engine with the Noko media image"]
async fn container_media_tools_cancellation_smoke() {
    let smoke = Smoke::new(None);
    let tools = smoke.admit().await.expect("real image admission");
    smoke
        .calls
        .slow_input
        .store(true, std::sync::atomic::Ordering::SeqCst);
    smoke.calls.calls.lock().unwrap().clear();
    while tokio::time::timeout(Duration::from_millis(1), smoke.calls.run_started.notified())
        .await
        .is_ok()
    {}
    let stage = Arc::new(SelfTestStage::create(smoke.parent.clone(), &smoke.root).unwrap());
    let stage_path = smoke.root.join(&stage.name);
    let wav = smoke.root.join("long.wav");
    let mut bytes = std::fs::read(stage_path.join("input")).unwrap()[..44].to_vec();
    let size = 60 * 16_000u32;
    bytes[4..8].copy_from_slice(&(36 + size).to_le_bytes());
    bytes[40..44].copy_from_slice(&size.to_le_bytes());
    bytes.resize(44 + size as usize, 0);
    std::fs::write(&wav, bytes).unwrap();
    std::fs::set_permissions(&wav, std::fs::Permissions::from_mode(0o444)).unwrap();
    let cancel = CancellationToken::new();
    let container_name = Mutex::new(None::<String>);
    let result = {
        let operation = run(
            &smoke,
            &tools.ffmpeg,
            stage.clone(),
            mount(&smoke, wav),
            ffmpeg::Operation::Normalize,
            &cancel,
        );
        tokio::pin!(operation);
        let result = tokio::select! {
            result = &mut operation => match result {
                Ok(result) => panic!("normalize completed before cancellation: exit={}, stdout_bytes={}, stderr_bytes={}", result.exit_code, result.stdout.len(), result.stderr.len()),
                Err(ffmpeg::RunError::Unsafe(error)) => panic!("normalize failed before cancellation: {error:?}"),
                Err(ffmpeg::RunError::ProcessExit) => panic!("normalize failed before cancellation: ProcessExit"),
                Err(ffmpeg::RunError::Cancelled) => panic!("normalize was cancelled before cancellation request"),
            },
            () = async {
                tokio::time::timeout(Duration::from_secs(60), smoke.calls.run_started.notified())
                    .await.expect("normalize engine run was not dispatched");
                let name = smoke.calls.calls.lock().unwrap().iter().rev()
                    .flat_map(|args| args.iter())
                    .find_map(|arg| arg.strip_prefix("--name="))
                    .expect("container name").to_owned();
                *container_name.lock().unwrap() = Some(name.clone());
                tokio::time::timeout(Duration::from_secs(30), async {
                    loop {
                        let output = tokio::process::Command::new(&smoke.engine)
                            .args(["container", "inspect", "--format", "{{.State.Running}}", &name])
                            .kill_on_drop(true)
                            .output()
                            .await
                            .expect("engine inspect");
                        if output.status.success() && String::from_utf8_lossy(&output.stdout).trim() == "true" {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                    }
                }).await.expect("container never reached running state");
                cancel.cancel();
            } => operation.await,
        };
        result
    };
    assert!(matches!(result, Err(ffmpeg::RunError::Cancelled)));
    assert!(
        smoke
            .calls
            .cancelled
            .load(std::sync::atomic::Ordering::SeqCst),
        "runner did not return ProcrunError::Cancelled"
    );
    let calls = smoke.calls.calls.lock().unwrap();
    assert!(calls.iter().any(|args| args.iter().any(|arg| arg == "run")));
    assert!(
        calls.iter().any(|args| args.iter().any(|arg| arg == "rm")),
        "engine cleanup not invoked: {calls:?}"
    );
    drop(calls);
    let name = container_name
        .into_inner()
        .unwrap()
        .expect("container name");
    let inspected = Command::new(&smoke.engine)
        .args(["container", "inspect", &name])
        .output()
        .unwrap();
    assert!(
        !inspected.status.success(),
        "cancelled container remains: {name}"
    );
    drop(stage);
    assert!(!stage_path.exists(), "stage was not cleaned");
    smoke.assert_clean();
}

#[tokio::test]
#[ignore = "requires a Linux container engine with the Noko media image"]
async fn container_media_tools_rejects_mismatched_image_smoke() {
    let image = std::env::var("NOKO_MEDIA_SMOKE_IMAGE").expect("NOKO_MEDIA_SMOKE_IMAGE");
    let other =
        std::env::var("NOKO_MEDIA_SMOKE_OTHER_IMAGE").expect("NOKO_MEDIA_SMOKE_OTHER_IMAGE");
    assert_ne!(image, other);
    let smoke = Smoke::new(Some(other.clone()));
    let inspected = Command::new(&smoke.engine)
        .args(["image", "inspect", "--format", "{{.Id}}", &other])
        .output()
        .unwrap();
    assert!(
        inspected.status.success(),
        "other image missing: {}",
        String::from_utf8_lossy(&inspected.stderr)
    );
    let inspected_id = String::from_utf8_lossy(&inspected.stdout);
    let inspected_id = inspected_id
        .trim()
        .strip_prefix("sha256:")
        .unwrap_or(inspected_id.trim());
    assert_eq!(
        inspected_id,
        other.strip_prefix("sha256:").unwrap_or(&other)
    );
    let error = match smoke.admit().await {
        Ok(_) => panic!("mismatched image was admitted"),
        Err(error) => error,
    };
    assert!(
        error.0.contains("does not match the admitted digest"),
        "unexpected error: {error:?}"
    );
    let calls = smoke.calls.calls.lock().unwrap();
    assert!(
        calls
            .iter()
            .any(|args| args.windows(2).any(|a| a == ["image", "inspect"]))
    );
    assert!(
        !calls.iter().any(|args| args.iter().any(|a| a == "run")),
        "engine run invoked: {calls:?}"
    );
    smoke.assert_clean();
}
