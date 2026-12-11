use super::*;
use noko_graphql::execution::DirectDriverRegistration;
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StepExecutionDriver, StepFailure, SuspensionBoundary},
    },
};
use noko_session::{ClaimedSessionStore, ExecutionId, StoreError};
use noko_store_sqlite::attempt_proof::{self, ClaimedStore};
use noko_workflow::validate::ValidationContext;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

pub(super) struct Driver {
    pub signal: Mutex<Option<oneshot::Sender<String>>>,
    pub wait: bool,
}
impl StepExecutionDriver for Driver {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            if step.step.id.as_str() == "start"
                && let Some(signal) = self.signal.lock().unwrap().take()
            {
                let _ = signal.send(snapshot.session_id.to_string());
            }
            if step.step.id.as_str() == "wait" && self.wait {
                cancel.cancelled().await;
                return Err(StepFailure {
                    kind: noko_session::model::FailureKind::Cancelled,
                    message: "cancelled".into(),
                    rerun_restart: None,
                    teardown: None,
                });
            }
            let mut output = snapshot.variables.clone();
            if step.step.id.as_str() == "start" {
                output["_rielaInput"] = json!({"communicationIds":[],"messages":[],"sourceStepIds":[],"stepId":"start","workflowExecutionId":snapshot.session_id.as_str()});
            }
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: json!({}),
            })
        })
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let result = self
                .execute_and_validate(step, snapshot, execution, cancel)
                .await?;
            output.validate_in_session(step, snapshot, result.accepted_output)
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(match step.step.id.as_str() {
            "prelude" => Some(StepId::new("start").unwrap()),
            "start" => Some(StepId::new("wait").unwrap()),
            _ => None,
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
            pending_route_publication: json!({}),
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Driver {
            signal: Mutex::new(None),
            wait: false,
        }
        .publish(step, snapshot, execution)
    }
}
pub(super) struct FixtureFactory {
    pub driver: Arc<dyn StepExecutionDriver>,
    pub clock: Arc<dyn Clock>,
    pub local: bool,
}
impl ExecutionFactory for FixtureFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        let transitions = if self.local {
            json!([{"fromStepId":"prelude","target":{"kind":"local","toStepId":"start"}},{"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"primary"}},{"fromStepId":"start","target":{"kind":"local","toStepId":"wait","label":"secondary"}}])
        } else {
            json!([{"fromStepId":"prelude","target":{"kind":"local","toStepId":"start"}},{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}])
        };
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "defaults":{"monitorInstance":{"enabled":true,"intervalSeconds":900}}, "nodes":[{"id":"prelude","kind":"agent"},{"id":"start","kind":"agent","jsonSchema":{"type":"object"}},{"id":"wait","kind":"agent"}], "loop":{"gates":[{"id":"review","stepId":"start"}]}, "transitions":transitions})).unwrap()).unwrap();
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition,
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: ["prelude", "start", "wait"]
                .into_iter()
                .map(|id| (NodeId::new(id).unwrap(), DispatchNode::Monitored))
                .collect(),
            monitored: self.driver.clone(),
            output: Arc::new(Output),
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
pub(super) fn provider(
    store: Arc<SqliteStore>,
    factory: Arc<FixtureFactory>,
    registry: Arc<SessionExecutionLockRegistry>,
) -> SqliteExecutionProvider {
    let mut provider = SqliteExecutionProvider::new(store, factory.clone(), factory.clock.clone())
        .with_execution_locks(registry)
        .with_direct_driver(
            DirectDriverRegistration::new("resume-fixture-v1".into(), factory.driver.clone())
                .unwrap(),
        );
    if factory.local {
        provider = provider.with_local_routes();
    }
    provider
}
struct Witness<'a> {
    driver: &'a dyn StepExecutionDriver,
    store: &'a SqliteStore,
    owner: &'a str,
}
impl StepExecutionDriver for Witness<'_> {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.store
                .record_execution_route(
                    &snapshot.session_id,
                    self.owner,
                    execution,
                    Some("resume-fixture-v1"),
                )
                .map_err(|e| StepFailure::from(e.to_string()))?;
            self.driver
                .execute_and_validate(step, snapshot, execution, cancel)
                .await
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.driver.publish(step, snapshot, execution)
    }
}
struct Boundary<'a>(&'a ClaimedStore<'a>);
impl SuspensionBoundary for Boundary<'_> {
    fn suspend(
        &self,
        expected: &SessionSnapshot,
        suspended: &SessionSnapshot,
    ) -> Result<bool, StoreError> {
        if expected.executions.is_empty() {
            return Ok(false);
        }
        self.0.release_claimed(expected, suspended)?;
        Ok(true)
    }
}
pub(super) async fn suspend(
    store: &SqliteStore,
    registry: &SessionExecutionLockRegistry,
    factory: &FixtureFactory,
    initial: SessionSnapshot,
    admission: &Value,
) -> SessionSnapshot {
    suspend_as(store, registry, factory, initial, admission, "owner").await
}

pub(super) async fn suspend_as(
    store: &SqliteStore,
    registry: &SessionExecutionLockRegistry,
    factory: &FixtureFactory,
    mut initial: SessionSnapshot,
    admission: &Value,
    owner: &str,
) -> SessionSnapshot {
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    initial.session_id = id.clone();
    initial.root_session_id = id.clone();
    initial.status = SessionStatus::Created;
    initial.current_step_id = Some(StepId::new("prelude").unwrap());
    initial.executions.clear();
    initial.messages.clear();
    let _lock = registry.acquire(id.as_str(), false).unwrap();
    attempt_proof::create_claimed(store, &initial, owner, "trusted", admission, "initial").unwrap();
    let claim = ClaimedStore::bind(store, &initial, owner, "initial").unwrap();
    let trusted = factory.resolve("trusted", None).unwrap();
    let validation = ValidationContext {
        catalog: &trusted.catalog,
        actions: &trusted.actions,
    };
    let request = PreflightRequest {
        definition: trusted.definition,
        payloads: &trusted.payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(3),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let witness = Witness {
        driver: factory.driver.as_ref(),
        store,
        owner,
    };
    let runtime = SequentialRun {
        store,
        clock: factory.clock.clone(),
        driver: &witness,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential_claimed_fresh_suspendable(
            request,
            &validation,
            initial,
            &runtime,
            store,
            &claim,
            &Boundary(&claim),
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Suspended);
    assert_eq!(result.executions.len(), 1);
    result
}
