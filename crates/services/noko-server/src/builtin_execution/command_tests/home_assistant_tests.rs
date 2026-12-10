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
async fn catalog_home_assistant_read_write_and_denial() {
    use noko_registry::{
        catalog::{Catalog, WorkflowQuery, WorkflowScope},
        mutable::MutableRegistry,
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (temp, mut host, _, _) = fixture();
    let root = temp.path().canonicalize().unwrap();
    let dir = root.join("workflows/flow");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), br#"{"id":"flow","nodes":[{"id":"read","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"state","entityId":"light.kitchen"}}},{"id":"write","kind":"plugin","pluginId":"noko/home-assistant-write","version":"1","config":{"options":{"operation":"service","domain":"light","service":"turn_on","target":{"entity_id":"light.kitchen"}}}},{"id":"denied","kind":"plugin","pluginId":"noko/home-assistant-write","version":"1","config":{"options":{"operation":"service","domain":"light","service":"turn_off","target":{"entity_id":"light.kitchen"}}}},{"id":"uncertain","kind":"plugin","pluginId":"noko/home-assistant-write","version":"1","config":{"options":{"operation":"service","domain":"light","service":"turn_on","target":{"entity_id":"light.kitchen"}}}},{"id":"denied_read","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"state","entityId":"light.bedroom"}}},{"id":"denied_indirect","kind":"plugin","pluginId":"noko/home-assistant-write","version":"1","config":{"options":{"operation":"service","domain":"light","service":"turn_on","target":{"entity_id":"light.kitchen","area_id":"house"}}}},{"id":"redirect","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"state","entityId":"light.kitchen"}}},{"id":"states","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"states"}}},{"id":"config","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"config"}}},{"id":"invalid_limit","kind":"plugin","pluginId":"noko/home-assistant-read","version":"1","config":{"options":{"operation":"states","limit":501}}}],"steps":[{"id":"r","nodeId":"read"},{"id":"w","nodeId":"write"},{"id":"d","nodeId":"denied"},{"id":"u","nodeId":"uncertain"},{"id":"dr","nodeId":"denied_read"},{"id":"di","nodeId":"denied_indirect"},{"id":"red","nodeId":"redirect"},{"id":"states","nodeId":"states"},{"id":"config","nodeId":"config"},{"id":"invalid_limit","nodeId":"invalid_limit"}]}"#).unwrap();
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
    let old = host
        .ports
        .grants
        .remove(&("origin".into(), WorkflowId::new("flow").unwrap()))
        .unwrap();
    host.ports
        .grants
        .insert((origin.clone(), WorkflowId::new("flow").unwrap()), old);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let redirect_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let redirect_address = redirect_listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        for (index, expected) in [
            "GET /api/states/light.kitchen ",
            "POST /api/services/light/turn_on ",
            "POST /api/services/light/turn_on ",
            "GET /api/states/light.kitchen ",
            "GET /api/states ",
            "GET /api/config ",
        ]
        .into_iter()
        .enumerate()
        {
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
                        .unwrap_or(0);
                    if data.len() >= end + 4 + len {
                        break;
                    }
                }
            }
            let wire = String::from_utf8_lossy(&data);
            assert!(wire.starts_with(expected));
            assert!(
                wire.to_ascii_lowercase()
                    .contains("authorization: bearer invented-secret")
            );
            if index == 2 {
                continue;
            } // Connection lost after a write: outcome is unknown.
            if index == 3 {
                stream.write_all(format!("HTTP/1.1 302 Found\r\nLocation: http://{redirect_address}/stolen\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).await.unwrap();
                continue;
            }
            let body = if index == 4 {
                r#"[{"entity_id":"light.kitchen","state":"on"},{"entity_id":"light.bedroom","state":"off"}]"#
            } else if index == 5 {
                r#"{"location_name":"synthetic"}"#
            } else if expected.starts_with("GET") {
                r#"{"entity_id":"light.kitchen","state":"on","invented-secret":"invented-secret"}"#
            } else {
                r#"[{"entity_id":"light.kitchen","state":"on"}]"#
            };
            stream
                .write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(250), redirect_listener.accept())
                .await
                .is_err()
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(250), listener.accept())
                .await
                .is_err()
        );
    });
    host.ports
        .grants
        .values_mut()
        .next()
        .unwrap()
        .home_assistant = Some(HomeAssistantGrant {
        origin: format!("http://{address}"),
        credential: "invented-secret".into(),
        entities: ["light.kitchen".into()].into(),
        services: ["light.turn_on".into()].into(),
        allow_config: true,
        timeout: Duration::from_secs(2),
    });
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("flow".into(), (origin, WorkflowId::new("flow").unwrap()))].into(),
        plugins: noko_workflow::validate::PluginCatalog {
            allowed: [
                PluginId::new("noko/home-assistant-read").unwrap(),
                PluginId::new("noko/home-assistant-write").unwrap(),
            ]
            .into(),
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
    for (index, ok) in [
        (0, true),
        (1, true),
        (2, false),
        (3, false),
        (4, false),
        (5, false),
        (6, false),
        (7, true),
        (8, true),
        (9, false),
    ] {
        let result = driver
            .execute_and_validate(
                &workflow.steps[index],
                &snapshot,
                &ExecutionId::new(format!("attempt{index}")).unwrap(),
                CancellationToken::new(),
            )
            .await;
        assert_eq!(result.is_ok(), ok);
        if let Ok(result) = result {
            let output = result.accepted_output;
            assert!(!output.to_string().contains("invented-secret"));
            if index == 0 {
                assert_eq!(output["payload"]["homeAssistant"]["state"]["state"], "on");
                assert_eq!(output["when"]["state_on"], true);
            } else if index == 1 {
                assert_eq!(output["payload"]["homeAssistant"]["changedCount"], 1);
            } else if index == 7 {
                assert_eq!(output["payload"]["homeAssistant"]["count"], 1);
                assert!(!output.to_string().contains("light.bedroom"));
            } else if index == 8 {
                assert_eq!(
                    output["payload"]["homeAssistant"]["config"]["location_name"],
                    "synthetic"
                );
            }
        }
    }
    server.await.unwrap();
}
