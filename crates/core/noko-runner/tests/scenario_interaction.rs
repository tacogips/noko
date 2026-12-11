#![cfg(unix)]
use noko_clock::FakeClock;
use noko_runner::{
    dispatch::{
        AttemptEventSink, AttemptExecutionContext, MonitoredNodeAdapter, ObservedBackendEvent,
    },
    library_events::{Interaction, InteractionError, LibraryEvent, LibraryEvents},
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
    scenario::{
        ScenarioAdapter, ScenarioInteraction, ScenarioMode, ScenarioNodeAdapter, ScenarioResponse,
    },
};
use noko_session::{
    AdapterFuture, ExecutionId, NodePayload, SessionEnvelope, SessionId, SessionSnapshot,
    StepEnvelope, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    collections::BTreeMap,
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

struct Sink;
impl AttemptEventSink for Sink {
    fn on_event(&self, _: ObservedBackendEvent) -> AdapterFuture<'_, ()> {
        Box::pin(async { Ok(()) })
    }
}
struct Driver(ScenarioNodeAdapter);
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let ctx = AttemptExecutionContext {
                session_envelope: serde_json::from_value::<SessionEnvelope>(
                    json!({"sessionId":"session"}),
                )
                .unwrap(),
                step_envelope: serde_json::from_value::<StepEnvelope>(
                    json!({"executionId":"exec","stepId":"step"}),
                )
                .unwrap(),
                cancel,
                teardown_timeout: std::time::Duration::from_secs(1),
                events: Arc::new(Sink),
            };
            let payload = NodePayload {
                input: json!(null),
                tool_policy: ToolPolicy {
                    preset: ToolPolicyPreset::Default,
                },
            };
            let output = self
                .0
                .execute_monitored(&payload, &ctx)
                .await
                .map_err(|e| StepFailure::from(e.to_string()))?
                .output;
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: json!({}),
            })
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

#[tokio::test]
async fn in_process_run_resumes_after_answers() {
    for interaction in [
        Interaction::Question {
            prompt: "Name?".into(),
            options: vec![],
        },
        Interaction::Permission {
            action: "Write?".into(),
            options: vec!["allow".into(), "deny".into()],
        },
    ] {
        let id = SessionId::new("session").unwrap();
        let bridge = LibraryEvents::new(id.clone(), 8);
        let mut events = bridge.subscribe();
        let response = ScenarioResponse {
            outcome: Ok(json!("unused")),
            usage: None,
            interaction: Some(ScenarioInteraction {
                request_id: "request".into(),
                interaction: interaction.clone(),
            }),
        };
        let driver = Driver(ScenarioNodeAdapter {
            selector: Arc::new(Mutex::new(ScenarioAdapter::new(
                ScenarioMode::Strict,
                BTreeMap::from([("node".into(), vec![response])]),
            ))),
            node_id: "node".into(),
            execution_index: 1,
            attempt: 1,
            events: Some(bridge.clone()),
        });
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&root.path().canonicalize().unwrap()).unwrap());
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(chrono::Utc::now())),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let validation = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo","nodes":[{"id":"step","kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap();
        let request = PreflightRequest {
            definition,
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let run = runner.run_sequential_with_initial_state(
            request,
            &validation,
            id.clone(),
            &runtime,
            json!({}),
            json!({}),
        );
        let answer = async {
            let event = events.recv().await.unwrap();
            assert_eq!(
                event,
                LibraryEvent::Question {
                    session_id: id,
                    request_id: "request".into(),
                    interaction: interaction.clone()
                }
            );
            if matches!(interaction, Interaction::Permission { .. }) {
                assert_eq!(
                    bridge.answer("request", json!("invalid")),
                    Err(InteractionError::InvalidAnswer)
                );
            }
            bridge.answer("request", json!("allow")).unwrap();
        };
        let (result, ()) = tokio::join!(run, answer);
        let result = result.unwrap();
        assert_eq!(result.executions[0].accepted_output, Some(json!("allow")));
    }
}
