//! Read-only graph preparation for rerun admission.

pub mod history;

use std::collections::BTreeSet;

use noko_workflow::{
    model::{StepId, TransitionTarget},
    validate::ValidatedWorkflow,
};

/// Return the target and its local continuation closure in a validated workflow.
/// Returns `None` when the target is absent. This does not authorize a rerun or
/// validate fanout history; callers must keep execution fenced until that succeeds.
#[must_use]
pub fn reachable_steps(workflow: &ValidatedWorkflow, target: &StepId) -> Option<BTreeSet<StepId>> {
    if !workflow.steps.iter().any(|step| &step.step.id == target) {
        return None;
    }
    let mut seen = BTreeSet::from([target.clone()]);
    let mut pending = vec![target.clone()];
    while let Some(step) = pending.pop() {
        for transition in workflow
            .definition
            .transitions()
            .iter()
            .filter(|t| t.from_step_id == step)
        {
            // Riela's `rerunGraphDestination`: a transition into another workflow
            // continues here at its resume step, never at the callee entry, and
            // a fanout also continues at its join.
            let destinations = match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => [Some(to_step_id), None],
                TransitionTarget::CrossWorkflow { resume_step_id, .. }
                | TransitionTarget::DynamicWorkflow { resume_step_id, .. } => {
                    [resume_step_id.as_ref(), None]
                }
                TransitionTarget::Fanout {
                    join_step_id,
                    target_step_id,
                    external_workflow_id,
                    ..
                } => [
                    external_workflow_id.is_none().then_some(target_step_id),
                    Some(join_step_id),
                ],
            };
            for id in destinations.into_iter().flatten() {
                if seen.insert(id.clone()) {
                    pending.push(id.clone());
                }
            }
        }
    }
    Some(seen)
}

#[cfg(test)]
mod tests;
