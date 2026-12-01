use super::media_dispatch_tests::Ports;
use super::*;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::execution::StepExecutionDriver;
use noko_session::{ExecutionId, SessionId, SessionSnapshot, SessionStatus};
use noko_workflow::{
    model::NodeId,
    validate::{DefaultValidator, ValidationContext},
};
use std::sync::atomic::{AtomicUsize, Ordering};

// No process or media decoder is run: the runner returns invented data and checks
// the confinement contract of every command passed by the catalog route.
struct VideoRunner {
    mode: AtomicUsize,
    processing: AtomicUsize,
}
impl ProcessRunner for VideoRunner {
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
            assert_eq!(spec.path, std::path::Path::new("/usr/bin/true"));
            assert_eq!(spec.extra_files.len(), 1);
            assert!(!spec.inherit_env);
            assert!(spec.stdin.is_none());
            assert!(
                spec.args
                    .windows(2)
                    .any(|w| w == ["-protocol_whitelist", "fd,pipe"])
            );
            assert!(spec.args.windows(2).any(|w| w == ["-fd", "3"]));
            assert!(spec.args.iter().any(|s| s == "fd:"));
            assert!(!spec.args.iter().any(|s| s.contains("/dev/fd")));
            let admission = spec
                .dir
                .as_ref()
                .unwrap()
                .to_string_lossy()
                .contains(".media-tool-test-");
            self.processing.fetch_add(1, Ordering::SeqCst);
            let probe = spec.args.iter().any(|s| s == "-show_streams");
            let gray = spec.args.iter().any(|s| s == "rawvideo");
            let jpeg = spec.args.iter().any(|s| s == "mjpeg");
            if jpeg && self.mode.load(Ordering::SeqCst) == 2 {
                cancel.cancel();
            }
            let stdout = if probe {
                if admission {
                    br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"0.25"}}"#.to_vec()
                } else if self.mode.load(Ordering::SeqCst) == 1 {
                    br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"30"}}"#.to_vec()
                } else {
                    br#"{"streams":[{"codec_type":"video"}],"format":{"duration":"30"}}"#.to_vec()
                }
            } else if gray {
                let mut samples = vec![10u8; 544];
                samples.extend((0..272).map(|i| if i % 2 == 0 { 10 } else { 20 }));
                samples
            } else if jpeg {
                b"\xff\xd8invented".to_vec()
            } else {
                panic!("unexpected process")
            };
            ProcessReport {
                result: Ok(RunResult {
                    stdout,
                    exit_code: if jpeg
                        && self.mode.load(Ordering::SeqCst) == 3
                        && !spec.args.iter().any(|arg| arg == "-sseof")
                    {
                        1
                    } else {
                        0
                    },
                    ..Default::default()
                }),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn catalog_video_frames_publication_reopen_empty_and_cancel() {
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), br#"{"id":"flow","nodes":[{"id":"audio","kind":"plugin","pluginId":"noko/video-frames","version":"1","config":{"options":{"intervalSeconds":10,"segments":[{"startSeconds":10,"endSeconds":15},{"startSeconds":20,"endSeconds":25}]}}},{"id":"other","kind":"plugin","pluginId":"noko/video-frames","version":"1","config":{"options":{"intervalSeconds":11}}},{"id":"retry","kind":"plugin","pluginId":"noko/video-frames","version":"1","config":{"options":{"intervalSeconds":12}}}],"steps":[{"id":"s","nodeId":"audio"},{"id":"other-step","nodeId":"other"},{"id":"retry-step","nodeId":"retry"}]}"#).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.clone()),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::Auto,
            name: "flow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let old_grant = host
        .ports
        .grants
        .remove(&("origin".into(), WorkflowId::new("flow").unwrap()))
        .unwrap();
    host.ports.grants.insert(
        (origin.clone(), WorkflowId::new("flow").unwrap()),
        old_grant,
    );
    let runner = Arc::new(VideoRunner {
        mode: AtomicUsize::new(0),
        processing: AtomicUsize::new(0),
    });
    let ports = host.ports.command.as_mut().unwrap();
    ports.runner = runner.clone();
    ports.pool = Arc::new(
        noko_sandbox::AdmissionPool::new(
            &root.join("audio-admission"),
            2,
            Duration::from_secs(5),
            Duration::ZERO,
        )
        .unwrap(),
    );
    let output_root = root.join("media-output");
    std::fs::create_dir(&output_root).unwrap();
    let bytes = b"RIFF....WAVEinvented waveform";
    let hash: String = ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    let reference = media::MediaArtifactReference {
        file_path: output_root.join("input.wav"),
        mime_type: "audio/wav".into(),
        byte_length: bytes.len() as u64,
        sha256: hash,
        format: "wav".into(),
        role: "speech".into(),
        fingerprint: "a".repeat(64),
    };
    std::fs::write(&reference.file_path, bytes).unwrap();
    std::fs::write(
        output_root.join("input.wav.manifest"),
        serde_json::to_vec(&reference).unwrap(),
    )
    .unwrap();
    host.ports.grants.values_mut().next().unwrap().media = Some(MediaGrant {
        max_input_bytes: 25_000_000,
        apple: None,
        command: None,
        tools: Some(MediaToolGrant {
            ffmpeg: "/usr/bin/true".into(),
            ffprobe: "/usr/bin/true".into(),
        }),
        artifacts: [
            (NodeId::new("audio").unwrap(), vec![reference.clone()]),
            (NodeId::new("other").unwrap(), vec![reference.clone()]),
            (NodeId::new("retry").unwrap(), vec![reference]),
        ]
        .into(),
        output_root: output_root.clone(),
        providers: Default::default(),
        default_provider: None,
        timeout: Duration::from_secs(5),
    });
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new("noko/video-frames").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: host.ports.clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: Default::default(),
        },
    });
    let composed = catalog_execution_factory(factory, Arc::new(Ports), host.ports).unwrap();
    let trusted = composed.resolve("flow", None).unwrap();
    let workflow = DefaultValidator
        .validate(
            trusted.definition,
            &ValidationContext {
                catalog: &trusted.catalog,
                actions: &trusted.actions,
            },
        )
        .unwrap();
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let now = chrono::Utc::now();
    let sid = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: sid.clone(),
        root_session_id: sid,
        parent_session_id: None,
        workflow_id: WorkflowId::new("flow").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    runner.mode.store(2, Ordering::SeqCst);
    assert!(
        driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("canceled").unwrap(),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert!(!std::fs::read_dir(&output_root).unwrap().any(|e| {
        e.unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".media-stage-")
    }));
    runner.mode.store(0, Ordering::SeqCst);
    let outcome = driver
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("success").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    let value = &outcome.accepted_output["videoFrames"];
    assert_eq!(value["sampled"], 3);
    assert_eq!(value["kept"], 2);
    assert_eq!(value["segments"][0]["frames"][0]["timeSeconds"], 0.0);
    assert_eq!(value["segments"][0]["frames"][0]["carried"], true);
    assert_eq!(value["segments"][1]["frames"][0]["timeSeconds"], 20.0);
    assert_eq!(value["segments"][1]["frames"][0]["carried"], false);
    assert_eq!(
        std::fs::read(value["frames"][0]["path"].as_str().unwrap()).unwrap(),
        b"\xff\xd8invented"
    );
    let runs = runner.processing.load(Ordering::SeqCst);
    drop(driver);
    let reopened = composed.driver(&workflow, &trusted.payloads).unwrap();
    let reused = reopened
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("reopen").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(reused.accepted_output["videoFrames"]["cached"], true);
    assert_eq!(reused.accepted_output["videoFrames"]["sampled"], 3);
    assert_eq!(runner.processing.load(Ordering::SeqCst), runs);
    runner.mode.store(1, Ordering::SeqCst);
    let empty = reopened
        .execute_and_validate(
            &workflow.steps[1],
            &snapshot,
            &ExecutionId::new("empty").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(empty.accepted_output["videoFrames"]["frames"], json!([]));
    runner.mode.store(3, Ordering::SeqCst);
    let retried = reopened
        .execute_and_validate(
            &workflow.steps[2],
            &snapshot,
            &ExecutionId::new("retry").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(retried.accepted_output["videoFrames"]["kept"], 1);
    assert_eq!(
        retried.accepted_output["videoFrames"]["frames"][0]["timeSeconds"],
        24.0
    );
}
