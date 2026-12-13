use noko_clock::Clock;
use noko_graphql::execution::{
    ExecutionFactory, ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow,
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{dispatch::MonitoredOutput, execution::StagedStepOutput},
};
use noko_session::{
    Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use tokio::sync::oneshot;

struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}

#[path = "../execution_launch/resume_fixture_support.rs"]
mod inner;

pub(crate) use inner::{Driver, FixtureFactory, provider, suspend, suspend_as};
