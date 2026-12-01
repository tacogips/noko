use super::*;
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        dispatch::MonitoredOutput,
        execution::{SequentialRun, StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::SessionStore;
use noko_workflow::{
    model::{NodeId, PluginId, WorkflowDefinition},
    plugin::AuthorizedPluginTarget,
    validate::{PluginCatalog, ValidatedStep, ValidationContext},
};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct OwnedStore {
    store: Arc<noko_store_sqlite::SqliteStore>,
    admission: Value,
}
impl SessionStore for OwnedStore {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, noko_session::StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), noko_session::StoreError> {
        match self.store.load(&snapshot.session_id) {
            Err(noko_session::StoreError::NotFound) => {
                self.store.create_owned_snapshot_with_admission(
                    snapshot,
                    "owner",
                    "example",
                    &self.admission,
                )
            }
            _ => self.store.save(snapshot),
        }
    }
}
struct Fixture(Arc<WorkflowOpsExecutor>);
impl noko_session::PluginExecutor for Fixture {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(unauthorized()) })
    }
    fn execute_for_step<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0
            .execute_for_step("noko/improve-workflow-context", request, authored, context)
    }
}
impl noko_session::AttachmentProjector for Fixture {
    fn project(
        &self,
        _: &noko_session::Attachment,
    ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Fixture {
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
impl StepExecutionDriver for Fixture {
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
        Ok(None)
    }
}
pub(super) async fn run(
    host: WorkflowOpsExecutor,
    bundle: noko_registry::bundle::resolved::ResolvedBundle,
    admission: Value,
) {
    let fixture = Arc::new(Fixture(Arc::new(host)));
    let definition = WorkflowDefinition::materialize(bundle.workflow)
        .unwrap()
        .with_source_pin(bundle.source_pin.unwrap());
    let payloads = bundle.node_payloads;
    let plugins = PluginCatalog {
        allowed: [PluginId::new("noko/improve-workflow-context").unwrap()].into(),
    };
    let validation = ValidationContext {
        catalog: &plugins,
        actions: &[],
    };
    let preflight = || PreflightRequest {
        definition: definition.clone(),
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
    let validated = runner.prepare(preflight(), &validation).unwrap().workflow;
    let clock = Arc::new(noko_clock::SystemClock);
    let driver = DispatchDriver {
        workflow: Arc::new(validated),
        nodes: [(
            NodeId::new("context").unwrap(),
            DispatchNode::Plugin {
                input: Value::Null,
                attachments: vec![],
            },
        )]
        .into(),
        monitored: fixture.clone(),
        output: fixture.clone(),
        clock: clock.clone(),
        plugin_resolver: None,
        plugin_executor: Some(fixture.clone()),
        projector: fixture.clone(),
        distributed: None,
    };
    let store = OwnedStore {
        store: fixture.0.store.as_ref().unwrap().clone(),
        admission,
    };
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = runner
        .run_sequential(
            preflight(),
            &validation,
            SessionId::new("runner").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(
        result.executions[0].accepted_output.as_ref().unwrap()["runDigest"]["sessionId"],
        "previous"
    );
}
