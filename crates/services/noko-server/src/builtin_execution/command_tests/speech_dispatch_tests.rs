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

struct Ports;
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
async fn catalog_dispatch_projects_host_artifact_and_transcribes() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let workflow_dir = root.join("workflows/flow");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), br#"{"id":"flow","nodes":[{"id":"speech","kind":"plugin","pluginId":"noko/speech-to-text","version":"1","config":{"attachmentIndex":0}}],"steps":[{"id":"s","nodeId":"speech"}]}"#).unwrap();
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
    let artifact = root.join("invented.wav");
    std::fs::write(&artifact, b"invented-audio").unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (started_tx, started_rx) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut started_tx = Some(started_tx);
        for attempt in 0..3 {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut data = Vec::new();
            let mut buf = [0; 4096];
            loop {
                let n = stream.read(&mut buf).await.unwrap();
                assert!(n > 0);
                data.extend_from_slice(&buf[..n]);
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
            assert!(String::from_utf8_lossy(&data).contains("invented-audio"));
            if attempt == 2 {
                started_tx.take().unwrap().send(()).unwrap();
                let _ = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf)).await;
                continue;
            }
            let body = if attempt == 0 {
                r#"{"text":"invented transcript"}"#.to_owned()
            } else {
                format!("{{\"text\":\"{}\"}}", "x".repeat(1_000_001))
            };
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes()).await;
        }
    });
    host.ports.grants.values_mut().next().unwrap().speech = Some(SpeechGrant {
        vendor: noko_ai_agents::core::Vendor::OpenAi,
        model: None,
        base_url: Some(format!("http://{address}/v1")),
        credential: "invented-secret".into(),
        timeout: Duration::from_secs(2),
        artifact_roots: vec![root],
        artifacts: [(
            NodeId::new("speech").unwrap(),
            vec![SpeechArtifactReference {
                file_path: artifact,
                mime_type: "audio/wav".into(),
            }],
        )]
        .into(),
    });
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [PluginId::new("noko/speech-to-text").unwrap()].into(),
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
    let other_target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/json-compose").unwrap(),
    };
    let reference = &match driver.nodes.get(&NodeId::new("speech").unwrap()).unwrap() {
        noko_runner::dispatch::driver::DispatchNode::Plugin { attachments, .. } => &attachments[0],
        _ => unreachable!(),
    };
    assert!(
        driver
            .projector
            .project_for_target(&other_target, reference)
            .is_err()
    );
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
        outcome.accepted_output,
        json!({"text":"invented transcript"})
    );
    assert!(
        driver
            .execute_and_validate(
                &workflow.steps[0],
                &snapshot,
                &ExecutionId::new("oversized").unwrap(),
                CancellationToken::new()
            )
            .await
            .is_err()
    );
    let cancel = CancellationToken::new();
    let execution_id = ExecutionId::new("cancelled").unwrap();
    let execution =
        driver.execute_and_validate(&workflow.steps[0], &snapshot, &execution_id, cancel.clone());
    tokio::pin!(execution);
    tokio::select! {
        started = tokio::time::timeout(Duration::from_secs(2), started_rx) => { started.unwrap().unwrap(); },
        _ = &mut execution => panic!("execution ended before cancellation"),
    }
    cancel.cancel();
    assert!(
        tokio::time::timeout(Duration::from_secs(2), execution)
            .await
            .unwrap()
            .is_err()
    );
    server.await.unwrap();
}

#[cfg(target_os = "macos")]
#[path = "speech_dispatch_tests/web_collect_tests.rs"]
mod web_collect_tests;

#[path = "sdk_dispatch_tests.rs"]
mod sdk_dispatch_tests;
