//! Controller-only projection dispatch.

use noko_session::{Projection, ProjectionError, ProjectionRequest, SessionSnapshot};
use noko_workflow::model::StepId;

/// Project a step inbox without invoking a remote adapter.
pub fn execute_projection(
    snapshot: &SessionSnapshot,
    step_id: &StepId,
) -> Result<Projection, ProjectionError> {
    snapshot.project(&ProjectionRequest {
        step_id: step_id.clone(),
    })
}
