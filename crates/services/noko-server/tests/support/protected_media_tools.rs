#[tokio::test]
#[ignore = "requires explicitly supplied protected FFmpeg and FFprobe executables"]
async fn protected_media_tools_smoke() {
    use super::super::ffmpeg::{self, Execution, Operation};
    use super::{AdmissionContext, MediaToolGrant, PinnedTools, Root, SelfTestStage};
    use std::{path::PathBuf, sync::Arc, time::Duration};

    let grant = MediaToolGrant {
        ffmpeg: PathBuf::from(
            std::env::var_os("NOKO_MEDIA_SMOKE_FFMPEG").expect("provide a protected FFmpeg path"),
        ),
        ffprobe: PathBuf::from(
            std::env::var_os("NOKO_MEDIA_SMOKE_FFPROBE").expect("provide a protected FFprobe path"),
        ),
    };
    let pins = PinnedTools::pin(&grant).expect("admit protected executable paths");
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let root = Arc::new(Root::open(&path, true, None).unwrap());
    let timeout = Duration::from_secs(5);
    let pool = Arc::new(
        noko_sandbox::AdmissionPool::new(&path.join("pool"), 2, timeout, Duration::ZERO).unwrap(),
    );
    let lifecycle = Arc::new(noko_adapter::command_result::CommandLifecycle::default());
    let runner: Arc<dyn noko_procrun::ProcessRunner> = Arc::new(noko_procrun::SystemProcessRunner);
    let cancel = tokio_util::sync::CancellationToken::new();
    let tools = pins
        .admit(AdmissionContext {
            parent: root.clone(),
            parent_path: &path,
            runner: &runner,
            pool: &pool,
            lifecycle: &lifecycle,
            timeout,
            cancel: &cancel,
        })
        .await
        .expect("probe the synthetic WAV through the admitted descriptor");
    let stage = Arc::new(SelfTestStage::create(root, &path).unwrap());
    let input = stage
        .root
        .open_readonly_descriptor_at_identity("input", 4044, stage.input.unwrap())
        .unwrap();
    let result = ffmpeg::run(Execution {
        tool: &tools.ffmpeg,
        lifecycle: &lifecycle,
        pool: &pool,
        runner: &runner,
        custody: stage.clone(),
        cancel: &cancel,
        deadline: tokio::time::Instant::now() + timeout,
        timeout,
        work: &stage.work,
        input,
        operation: Operation::Normalize,
    })
    .await
    .expect("transcode the synthetic WAV through the admitted descriptor");
    assert!(result.stdout.len() > 512);
    assert_eq!(result.survivors, 0);
}
