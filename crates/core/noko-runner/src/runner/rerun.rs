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
        if let Some(authored) = workflow.definition.steps().iter().find(|s| s.id == step) {
            for transition in &authored.transitions {
                for id in
                    std::iter::once(&transition.to_step_id).chain(transition.resume_step_id.iter())
                {
                    if seen.insert(id.clone()) {
                        pending.push(id.clone());
                    }
                }
            }
        }
        for transition in workflow
            .definition
            .transitions()
            .iter()
            .filter(|t| t.from_step_id == step)
        {
            let mut add = |id: &StepId| {
                if seen.insert(id.clone()) {
                    pending.push(id.clone());
                }
            };
            match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => add(to_step_id),
                TransitionTarget::CrossWorkflow {
                    entry_step_id,
                    resume_step_id,
                    ..
                } => {
                    if let Some(id) = entry_step_id {
                        add(id);
                    }
                    if let Some(id) = resume_step_id {
                        add(id);
                    }
                }
                TransitionTarget::DynamicWorkflow { resume_step_id, .. } => {
                    if let Some(id) = resume_step_id {
                        add(id);
                    }
                }
                TransitionTarget::Fanout {
                    join_step_id,
                    target_step_id,
                    ..
                } => {
                    add(target_step_id);
                    add(join_step_id);
                }
            }
        }
    }
    Some(seen)
}
