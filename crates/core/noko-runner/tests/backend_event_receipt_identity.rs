use chrono::Utc;
use noko_clock::FakeClock;
use noko_runner::{
    dispatch::{
        AttemptExecutionContext, BackendEventReceipt, MonitoredNodeAdapter, ObservedBackendEvent,
    },
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::{MonitoredConfig, MonitoredDriver, MonitoredKind, MonitoredOutput},
        execution::{SequentialRun, StagedStepOutput},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, ExecutionId, MemStore, NodeOutcome, NodePayload, SessionId,
    SessionSnapshot, SessionStore, StepExecution, ToolPolicy, ToolPolicyPreset,
};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition, policy::resolve_stall_recovery},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Store(MemStore);
impl SessionStore for Store {
    fn execution_persistence(&self) -> noko_session::ExecutionPersistence {
        noko_session::ExecutionPersistence::Durable
    }
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, noko_session::StoreError> {
        self.0.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), noko_session::StoreError> {
        self.0.save(snapshot)
    }
    fn reserve_attempt_proof(
        &self,
        _: &SessionId,
        _: &ExecutionId,
    ) -> Result<(), noko_session::StoreError> {
        Ok(())
    }
    fn settle_attempt_proof(
        &self,
        _: &SessionId,
        _: &ExecutionId,
    ) -> Result<(), noko_session::StoreError> {
        Ok(())
    }
}
#[derive(Default)]
struct Receipt(Mutex<Vec<(SessionId, ExecutionId)>>);
impl BackendEventReceipt for Receipt {
    fn persist<'a>(&'a self, _: &'a ObservedBackendEvent) -> AdapterFuture<'a, ()> {
        Box::pin(async { Err(AdapterError("identity missing".into())) })
    }
    fn persist_attempt<'a>(
        &'a self,
        session: &'a SessionId,
        execution: &'a ExecutionId,
        _: &'a ObservedBackendEvent,
    ) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            self.0
                .lock()
                .unwrap()
                .push((session.clone(), execution.clone()));
            Ok(())
        })
    }
}
struct Agent;
impl MonitoredNodeAdapter for Agent {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            ctx.events
                .on_event(ObservedBackendEvent {
                    kind: "message".into(),
                    is_heartbeat: false,
                    backend_session_id: None,
                    streamed_text_delta: None,
                    payload: Value::Null,
                    observed_at: Utc::now(),
                })
                .await?;
            Ok(NodeOutcome {
                output: json!({"ok":true}),
            })
        })
    }
}
struct Output;
impl MonitoredOutput for Output {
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
#[tokio::test]
async fn monitored_event_receipt_has_attempt_identity() {
    let clock = Arc::new(FakeClock::new(Utc::now()));
    let receipt = Arc::new(Receipt::default());
    let driver = MonitoredDriver {
        nodes: BTreeMap::from([(
            NodeId::new("n").unwrap(),
            MonitoredConfig {
                kind: MonitoredKind::Agent {
                    adapter: Arc::new(Agent),
                    force_read_only: false,
                },
                payload: NodePayload {
                    input: Value::Null,
                    tool_policy: ToolPolicy {
                        preset: ToolPolicyPreset::Default,
                    },
                },
                stall: resolve_stall_recovery(None, None, None, None),
                deadline: None,
                teardown_timeout: Duration::from_secs(1),
            },
        )]),
        clock: clock.clone(),
        receipt: receipt.clone(),
        observer: None,
        follow_up: None,
        workspace_probe: None,
        output: Arc::new(Output),
    };
    let store = Store::default();
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]})).unwrap(),
    )
    .unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: None,
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let session = SessionId::new("receipt-identity").unwrap();
    let result = WorkflowRunner::default()
        .run_sequential(request, &validation, session.clone(), &runtime)
        .await
        .unwrap();
    assert_eq!(
        *receipt.0.lock().unwrap(),
        vec![(session, result.executions[0].execution_id.clone())]
    );
}
