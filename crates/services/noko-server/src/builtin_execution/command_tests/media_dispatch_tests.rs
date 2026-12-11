use super::*;
use noko_graphql::execution::{NativeHost, NativeInputs};
use noko_runner::runner::{
    dispatch::MonitoredOutput,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_workflow::{
    model::{NodeId, StepId},
    validate::{DefaultValidator, ValidatedStep, ValidationContext},
};

pub(super) struct Ports;
impl AttachmentProjector for Ports {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        Err(ProjectionError::InvalidAttachment)
    }
}
impl MonitoredOutput for Ports {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
impl StepExecutionDriver for Ports {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}
impl NativeHost for Ports {
    fn allow_legacy_unqualified_inputs(&self) -> bool {
        true
    }
    fn inputs(&self, _: &NodeId) -> Result<NativeInputs, ExecutionRejection> {
        unreachable!()
    }
}

#[tokio::test]
async fn catalog_dispatch_synthesizes_and_publishes_audio() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), br#"{"id":"flow","nodes":[{"id":"tts","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":{"provider":"openai","text":"synthetic text"}}],"steps":[{"id":"s","nodeId":"tts"}]}"#).unwrap();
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
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut data = Vec::new();
        let mut buffer = [0; 4096];
        loop {
            let n = stream.read(&mut buffer).await.unwrap();
            assert!(n > 0);
            data.extend_from_slice(&buffer[..n]);
            if let Some(end) = data.windows(4).position(|w| w == b"\r\n\r\n") {
                let headers = String::from_utf8_lossy(&data[..end]);
                let len: usize = headers
                    .lines()
                    .find_map(|line| {
                        line.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .and_then(|v| v.trim().parse().ok())
                    })
                    .unwrap();
                if data.len() >= end + 4 + len {
                    break;
                }
            }
        }
        let wire = String::from_utf8_lossy(&data);
        assert!(wire.starts_with("POST /v1/audio/speech "));
        assert!(wire.contains("synthetic text"));
        let body = b"ID3synthetic-audio";
        let headers = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        stream.write_all(headers.as_bytes()).await.unwrap();
        stream.write_all(body).await.unwrap();
    });
    let output_root = root.join("media-output");
    std::fs::create_dir(&output_root).unwrap();
    host.ports.grants.values_mut().next().unwrap().media = Some(MediaGrant {
        max_input_bytes: 25_000_000,
        apple: None,
        command: None,
        tools: None,
        artifacts: Default::default(),
        output_root,
        providers: [(
            noko_ai_agents::utilities::synthesis::Provider::OpenAi,
            MediaProviderGrant {
                base_url: format!("http://{address}/v1"),
                credential: Some("invented-secret".into()),
                default_model: None,
                models: Default::default(),
            },
        )]
        .into(),
        default_provider: None,
        timeout: Duration::from_secs(2),
    });
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new("noko/text-to-speech").unwrap()].into(),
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
    let outcome = driver
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(
        outcome.accepted_output["textToSpeech"]["status"],
        "completed"
    );
    let path = outcome.accepted_output["textToSpeech"]["artifact"]["filePath"]
        .as_str()
        .unwrap();
    assert_eq!(std::fs::read(path).unwrap(), b"ID3synthetic-audio");
    server.await.unwrap();

    drop(driver);
    let driver = composed.driver(&workflow, &trusted.payloads).unwrap();
    let reused = driver
        .execute_and_validate(
            &workflow.steps[0],
            &snapshot,
            &ExecutionId::new("retry").unwrap(),
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(reused.accepted_output["textToSpeech"]["cached"], true);
    assert_eq!(
        reused.accepted_output["textToSpeech"]["artifact"]["filePath"],
        path
    );

    let canceled = CancellationToken::new();
    canceled.cancel();
    assert!(
        driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("canceled").unwrap(),
                canceled,
            )
            .await
            .is_err()
    );
}

struct LocalFake {
    apple: bool,
}
impl ProcessRunner for LocalFake {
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
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert_eq!(spec.stdin.as_deref(), Some(b"synthetic text".as_slice()));
            assert!(!spec.inherit_env);
            assert!(spec.env.iter().all(|(key, value)| {
                !key.contains("unrelated-provider-secret")
                    && !value.contains("unrelated-provider-secret")
            }));
            let audio = b"RIFF....WAVEgenerated synthetic waveform bytes for catalog testing";
            if self.apple {
                assert_eq!(spec.path, std::path::Path::new("/usr/bin/say"));
                assert_eq!(spec.args[0], "-o");
                assert!(spec.extra_files.is_empty());
                std::fs::write(&spec.args[1], audio).unwrap();
            } else {
                assert_eq!(spec.path, std::path::Path::new("/dev/fd/3"));
                assert_eq!(spec.extra_files.len(), 1);
            }
            ProcessReport {
                result: Ok(RunResult {
                    stdout: if self.apple { vec![] } else { audio.to_vec() },
                    ..Default::default()
                }),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}
#[tokio::test]
async fn catalog_local_providers_publish_synthetic_audio() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    #[cfg(target_os = "macos")]
    let providers = ["apple", "command"].as_slice();
    #[cfg(not(target_os = "macos"))]
    let providers = ["command"].as_slice();
    for &provider in providers {
        let (temp, mut host, _, _) = fixture();
        let root = temp.path().canonicalize().unwrap();
        let workflow_dir = root.join("workflows/flow");
        std::fs::create_dir_all(&workflow_dir).unwrap();
        std::fs::write(workflow_dir.join("workflow.json"), format!(r#"{{"id":"flow","nodes":[{{"id":"tts","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":{{"provider":"{provider}","text":"synthetic text"}}}}],"steps":[{{"id":"s","nodeId":"tts"}}]}}"#)).unwrap();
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
        host.ports.command.as_mut().unwrap().runner = Arc::new(LocalFake {
            apple: provider == "apple",
        });
        let output_root = root.join("media-output");
        std::fs::create_dir(&output_root).unwrap();
        host.ports.grants.values_mut().next().unwrap().media = Some(MediaGrant {
            max_input_bytes: 25_000_000,
            apple: (provider == "apple").then_some(AppleTtsConfig),
            command: (provider == "command").then_some(CommandTtsConfig {
                program: "/usr/bin/true".into(),
                arguments: vec!["fixed".into()],
                format: "wav".into(),
            }),
            tools: None,
            artifacts: Default::default(),
            output_root: output_root.clone(),
            providers: [(
                noko_ai_agents::utilities::synthesis::Provider::ElevenLabs,
                MediaProviderGrant {
                    base_url: "https://example.invalid".into(),
                    credential: Some("unrelated-provider-secret".into()),
                    default_model: None,
                    models: Default::default(),
                },
            )]
            .into(),
            default_provider: None,
            timeout: Duration::from_secs(2),
        });
        let factory = Arc::new(InlineCatalogFactory {
            catalog,
            selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
            plugins: noko_workflow::validate::PluginCatalog {
                allowed: [PluginId::new("noko/text-to-speech").unwrap()].into(),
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
        let outcome = driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("attempt").unwrap(),
                CancellationToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(
            outcome.accepted_output["textToSpeech"]["status"],
            "completed"
        );
        let path = outcome.accepted_output["textToSpeech"]["artifact"]["filePath"]
            .as_str()
            .unwrap();
        assert_eq!(
            std::fs::read(path).unwrap(),
            b"RIFF....WAVEgenerated synthetic waveform bytes for catalog testing"
        );
        assert!(!std::fs::read_dir(output_root).unwrap().any(|entry| {
            entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".tts-stage-")
        }));
    }
}
