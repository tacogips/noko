//! Synthetic outputs through the real sequential runner and catalog-backed apply host.
use super::*;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            PublishedStepRoute, SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure,
            StepPublication,
        },
    },
};
use noko_session::{SessionStore, StoreError};
use noko_workflow::{
    model::{WorkflowDefinition, WorkflowSourcePin},
    validate::ValidatedStep,
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct OwnedStore<'a> {
    store: &'a noko_store_sqlite::SqliteStore,
    admission: Value,
}
impl SessionStore for OwnedStore<'_> {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        match self.store.load(&snapshot.session_id) {
            Err(StoreError::NotFound) => self.store.create_owned_snapshot_with_admission(
                snapshot,
                "owner",
                "example",
                &self.admission,
            ),
            _ => self.store.save(snapshot),
        }
    }
}
struct Driver<'a> {
    driver: &'a noko_runner::dispatch::driver::DispatchDriver,
    ctx: Value,
    proposal: Value,
}
impl StepExecutionDriver for Driver<'_> {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution_id: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let output = match step.step.id.as_str() {
                "context" => self.ctx.clone(),
                "proposer" => self.proposal.clone(),
                "apply" => {
                    let identity = PluginExecutionIdentity {
                        workflow_execution_id: snapshot.session_id.clone(),
                        step_execution_id: execution_id.clone(),
                        attempt: NonZeroU32::MIN,
                        predecessors: vec![],
                    };
                    let request = PluginExecutionRequest {
                        operation_id: noko_runner::dispatch::plugin::operation_id(
                            snapshot.session_id.as_str(),
                            execution_id.as_str(),
                        ),
                        input: Value::Null,
                        attachments: vec![],
                        cancel,
                    };
                    let context = PluginDispatchContext {
                        workflow_id: &snapshot.workflow_id,
                        step_id: &step.step.id,
                        execution_identity: Some(&identity),
                        fanout_join: None,
                    };
                    self.driver
                        .plugin_executor
                        .as_ref()
                        .unwrap()
                        .execute_for_step(
                            &noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn {
                                canonical_id: noko_workflow::model::PluginId::new(
                                    "noko/improve-workflow-apply",
                                )
                                .unwrap(),
                            },
                            &request,
                            Default::default(),
                            context,
                        )
                        .await
                        .map_err(|e| StepFailure::from(e.0))?
                        .output
                }
                _ => return Err(StepFailure::from("unexpected step".to_owned())),
            };
            Ok(StagedStepOutput {
                accepted_output: output,
                pending_route_publication: Value::Null,
            })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(match step.step.id.as_str() {
            "context" => Some(StepId::new("proposer").unwrap()),
            "proposer" => Some(StepId::new("apply").unwrap()),
            _ => None,
        })
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        let next_step_id = self.publish(step, snapshot, execution)?;
        Ok(StepPublication {
            deliver_accepted_output: next_step_id.is_some(),
            route: PublishedStepRoute {
                next_step_id,
                transition_label: None,
            },
            accepted_review: None,
            fanout: None,
        })
    }
}
pub(super) async fn run(
    host: &WorkflowOpsExecutor,
    driver: &noko_runner::dispatch::driver::DispatchDriver,
    document: &noko_registry::definition::document::Document,
    source: &WorkflowSourcePin,
    admission: Value,
    ctx: Value,
    proposal: Value,
) {
    let definition = WorkflowDefinition::materialize(document.runtime.workflow.clone())
        .unwrap()
        .with_source_pin(source.clone());
    let preflight = || PreflightRequest {
        definition: definition.clone(),
        payloads: &document.runtime.node_payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(3),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let store = OwnedStore {
        store: host.store.as_ref().unwrap(),
        admission,
    };
    let driver = Driver {
        driver,
        ctx,
        proposal,
    };
    let runtime = SequentialRun {
        store: &store,
        clock: Arc::new(noko_clock::SystemClock),
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential(
            preflight(),
            &ValidationContext {
                catalog: &noko_workflow::validate::PluginCatalog {
                    allowed: [
                        noko_workflow::model::PluginId::new("noko/improve-workflow-context")
                            .unwrap(),
                        noko_workflow::model::PluginId::new("noko/improve-workflow-apply").unwrap(),
                    ]
                    .into(),
                },
                actions: &[],
            },
            SessionId::new("runner").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(result.executions.len(), 3);
    assert_eq!(
        result.executions[2].accepted_output.as_ref().unwrap()["status"],
        "applied"
    );
    assert_eq!(result.messages.len(), 2);
}
