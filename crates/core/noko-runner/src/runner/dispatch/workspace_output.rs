//! Bind the host's fanout workspace to a monitored driver's publication seam.
use std::{path::Path, path::PathBuf, sync::Arc};

use noko_session::{SessionSnapshot, StepExecution};
use noko_workflow::{model::StepId, validate::ValidatedStep};
use serde_json::Value;

use super::MonitoredOutput;
use crate::runner::execution::{
    PublishedStepRoute, StagedStepOutput, StepFailure, StepPublication,
};

/// An output publisher that also carries the host-authorized workspace in which
/// fanout change evidence is observed and written.
pub struct FanoutWorkspaceOutput {
    pub root: PathBuf,
    pub inner: Arc<dyn MonitoredOutput>,
}

impl MonitoredOutput for FanoutWorkspaceOutput {
    fn fanout_workspace_root(&self) -> Option<&Path> {
        Some(&self.root)
    }
    fn validate_and_stage(
        &self,
        step: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        self.inner.validate_and_stage(step, output)
    }
    fn requires_shared_staging(&self) -> bool {
        self.inner.requires_shared_staging()
    }
    fn validate_in_session(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        output: Value,
    ) -> Result<StagedStepOutput, StepFailure> {
        self.inner.validate_in_session(step, snapshot, output)
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.inner.publish(step, snapshot, execution)
    }
    fn publish_route(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<PublishedStepRoute, String> {
        self.inner.publish_route(step, snapshot, execution)
    }
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<StepPublication, String> {
        self.inner.publish_step(step, snapshot, execution)
    }
}
