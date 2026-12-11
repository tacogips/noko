//! The fanout whose staged, unpublished output a resumed run still has to finish.
use super::{super::unavailable, *};
use noko_runner::runner::execution::StepPublication;

pub(super) type StagedFanout = (
    noko_session::ExecutionId,
    String,
    noko_workflow::model::StepId,
    Option<noko_workflow::model::StepId>,
);

// Reclaim pinned waves before the runner checks their external callee pins.
pub(super) fn staged_local_fanout(
    publication: StepPublication,
    execution: &noko_session::ExecutionId,
) -> Option<StagedFanout> {
    publication.fanout.and_then(|fanout| {
        fanout.declaration.group_id.map(|group| {
            (
                execution.clone(),
                group,
                fanout.target_step_id,
                publication.route.next_step_id,
            )
        })
    })
}

/// What the host can prove about the interrupted source step.
pub(super) struct Source {
    /// Its attempt runs on a route the claim records.
    pub claimed: bool,
    /// The workflow calls other workflows.
    pub calls: bool,
    /// A callee resolver is bound.
    pub callees: bool,
    /// The host composed an array-gather route.
    pub gather: bool,
}

/// Return the staged fanout of the running execution, and whether its wave may
/// still be unpinned. A workflow that calls no other workflow resumes its local
/// fanout like a calling one, as Riela does. Pinning precedes every child
/// admission, so a missing wave of local branches proves nothing ran; an
/// external fanout stays fail-closed.
pub(super) fn select(
    driver: &DispatchDriver,
    step: &noko_workflow::validate::ValidatedStep,
    snapshot: &SessionSnapshot,
    execution: &noko_session::StepExecution,
    source: &Source,
) -> Result<(Option<StagedFanout>, bool), ExecutionRejection> {
    if execution.accepted_output.is_none() || execution.pending_route_publication().is_none() {
        return Ok((None, false));
    }
    let publication = driver
        .publish_step(step, snapshot, execution)
        .map_err(|_| unavailable())?;
    let Some(fanout) = &publication.fanout else {
        return Ok((None, false));
    };
    let local = fanout.external.is_none() && !source.calls;
    let admitted = source.gather || (source.claimed && (local || source.callees));
    if !admitted {
        return Ok((None, false));
    }
    let unpinned = fanout.cross_workflow || fanout.external.is_none();
    Ok((
        staged_local_fanout(publication, &execution.execution_id),
        unpinned,
    ))
}
