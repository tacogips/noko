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
struct AudioRunner {
    mode: AtomicUsize,
    processing: AtomicUsize,
}
impl ProcessRunner for AudioRunner {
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
            if !admission {
                self.processing.fetch_add(1, Ordering::SeqCst);
            }
            let probe = spec.args.iter().any(|s| s == "-show_streams");
            let silence = spec.args.iter().any(|s| s.starts_with("silencedetect="));
            let cut = spec.args.iter().any(|s| s == "-ss");
            if cut && self.mode.load(Ordering::SeqCst) == 2 {
                cancel.cancel();
            }
            let stdout = if probe {
                if admission {
                    br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"0.25"}}"#.to_vec()
                } else {
                    br#"{"streams":[{"codec_type":"audio"}],"format":{"duration":"45.0"}}"#.to_vec()
                }
            } else if silence {
                Vec::new()
            } else if self.mode.load(Ordering::SeqCst) == 1 {
                b"invalid".to_vec()
            } else {
                b"ID3invented-audio".to_vec()
            };
            ProcessReport {
                result: Ok(RunResult {
                    stdout,
                    ..Default::default()
                }),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn catalog_audio_segments_publication_reopen_failure_and_cancel() {
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), br#"{"id":"flow","nodes":[{"id":"audio","kind":"plugin","pluginId":"noko/audio-segments","version":"1","config":{"segmentSeconds":30}},{"id":"other","kind":"plugin","pluginId":"noko/audio-segments","version":"1","config":{"segmentSeconds":30}}],"steps":[{"id":"s","nodeId":"audio"},{"id":"other-step","nodeId":"other"}]}"#).unwrap();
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
    let runner = Arc::new(AudioRunner {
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
        artifacts: [(NodeId::new("audio").unwrap(), vec![reference])].into(),
        output_root: output_root.clone(),
        providers: Default::default(),
        default_provider: None,
        timeout: Duration::from_secs(5),
    });
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new("noko/audio-segments").unwrap()].into(),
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
    // The other node has no artifact grant and must not receive the first node's input.
    assert!(
        driver
            .execute_and_validate(
                &workflow.steps[1],
                &snapshot,
                &ExecutionId::new("other").unwrap(),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    assert_eq!(runner.processing.load(Ordering::SeqCst), 0);
    // Fail and cancel before any successful publication; retry must perform work.
    runner.mode.store(1, Ordering::SeqCst);
    assert!(
        driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("failure").unwrap(),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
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
    let value = &outcome.accepted_output["audioSegments"];
    assert_eq!(value["status"], "completed");
    assert_eq!(value["durationSeconds"], 45.0);
    assert!(!value["segments"].as_array().unwrap().is_empty());
    assert_eq!(
        std::fs::read(value["audio"]["filePath"].as_str().unwrap()).unwrap(),
        b"ID3invented-audio"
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
    assert_eq!(reused.accepted_output["audioSegments"]["cached"], true);
    assert_eq!(runner.processing.load(Ordering::SeqCst), runs);
    let artifact = value["segments"][0]["artifact"].clone();
    let projector = media_projection::MediaArtifactProjector {
        root: output_root.clone(),
        max_input_bytes: 25_000_000,
        pinned_root: Arc::new(noko_fsafe::Root::open(&output_root, true, None).unwrap()),
        references: vec![artifact.clone()],
    };
    let attachment = noko_session::Attachment {
        value: artifact.clone(),
    };
    assert!(noko_session::AttachmentProjector::project(&projector, &attachment).is_ok());
    std::fs::write(artifact["filePath"].as_str().unwrap(), b"ID3tampered").unwrap();
    assert!(noko_session::AttachmentProjector::project(&projector, &attachment).is_err());
}
