#![cfg(target_os = "macos")]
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
#[ignore = "opt-in native macOS smoke using the installed Fred voice"]
async fn apple_say_offline_catalog_smoke() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    {
        let provider = "apple";
        let (temp, mut host, _, _) = fixture();
        let root = temp.path().canonicalize().unwrap();
        let workflow_dir = root.join("workflows/flow");
        std::fs::create_dir_all(&workflow_dir).unwrap();
        std::fs::write(workflow_dir.join("workflow.json"), format!(r#"{{"id":"flow","nodes":[{{"id":"tts","kind":"plugin","pluginId":"noko/text-to-speech","version":"1","config":{{"provider":"{provider}","text":"Invented blue moon.","voice":"Fred"}}}}],"steps":[{{"id":"s","nodeId":"tts"}}]}}"#)).unwrap();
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
        host.ports.command.as_mut().unwrap().runner = Arc::new(noko_procrun::SystemProcessRunner);
        let output_root = root.join("media-output");
        std::fs::create_dir(&output_root).unwrap();
        host.ports.grants.values_mut().next().unwrap().media = Some(MediaGrant {
            max_input_bytes: 25_000_000,
            apple: Some(AppleTtsConfig),
            command: None,
            tools: None,
            artifacts: Default::default(),
            output_root: output_root.clone(),
            providers: Default::default(),
            default_provider: None,
            timeout: Duration::from_secs(30),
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
        let bytes = std::fs::read(path).expect("published artifact is readable");
        assert!(std::path::Path::new(path).starts_with(&output_root));
        assert!(bytes.len() > 44 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WAVE");
        let artifact = &outcome.accepted_output["textToSpeech"]["artifact"];
        assert_eq!(artifact["byteLength"].as_u64(), Some(bytes.len() as u64));
        let digest: String = ring::digest::digest(&ring::digest::SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        assert_eq!(artifact["sha256"].as_str(), Some(digest.as_str()));
        assert_eq!(outcome.accepted_output["textToSpeech"]["played"], false);
        assert!(!std::fs::read_dir(&output_root).unwrap().any(|entry| {
            entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .starts_with(".tts-stage-")
        }));
    }
}
