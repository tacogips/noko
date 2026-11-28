//! Workflow transitions and graph traversal.

use serde::{Deserialize, Serialize};

use super::{StepId, TransitionLabel, WorkflowId};

/// Transition authored inside a step; its source is the containing step.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StepTransition {
    pub to_step_id: StepId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_workflow_id: Option<WorkflowId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_step_id: Option<StepId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<TransitionLabel>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub condition: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fanout: Option<crate::fanout::FanoutDeclaration>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dynamic_workflow: Option<crate::dynamic::DynamicPolicy>,
}

/// A transition destination and its optional routing predicate.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
pub enum TransitionTarget {
    Local {
        to_step_id: StepId,
        condition: Option<String>,
        label: Option<TransitionLabel>,
    },
    CrossWorkflow {
        workflow_id: WorkflowId,
        entry_step_id: Option<StepId>,
        resume_step_id: Option<StepId>,
        condition: Option<String>,
        label: Option<TransitionLabel>,
    },
    DynamicWorkflow {
        resume_step_id: Option<StepId>,
        policy: crate::dynamic::DynamicPolicy,
        condition: Option<String>,
        label: Option<TransitionLabel>,
    },
    Fanout {
        fanout_decl: Box<crate::fanout::FanoutDeclaration>,
        target_step_id: StepId,
        join_step_id: StepId,
        external_workflow_id: Option<WorkflowId>,
        condition: Option<String>,
        label: Option<TransitionLabel>,
    },
}

impl TransitionTarget {
    /// The routing label, if present.
    #[must_use]
    pub fn label(&self) -> Option<&TransitionLabel> {
        match self {
            Self::Local { label, .. }
            | Self::CrossWorkflow { label, .. }
            | Self::DynamicWorkflow { label, .. }
            | Self::Fanout { label, .. } => label.as_ref(),
        }
    }
}

/// A directed transition from a step.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Transition {
    pub from_step_id: StepId,
    pub target: TransitionTarget,
}

/// A graph view in authored declaration order.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct WorkflowGraph {
    pub steps: Vec<StepId>,
    pub transitions: Vec<Transition>,
}

impl WorkflowGraph {
    /// All outgoing transitions in declaration order.
    pub fn out_transitions<'a>(
        &'a self,
        step: &'a StepId,
    ) -> impl Iterator<Item = &'a Transition> + 'a {
        self.transitions
            .iter()
            .filter(move |transition| &transition.from_step_id == step)
    }

    /// Return the unique unconditional local successor, matching the formal graph model.
    #[must_use]
    pub fn next_unconditional_local<'a>(&'a self, step: &'a StepId) -> Option<&'a StepId> {
        let mut outgoing = self.out_transitions(step);
        let transition = outgoing.next()?;
        if outgoing.next().is_some() || !is_unconditional_label(transition.target.label()) {
            return None;
        }
        match &transition.target {
            TransitionTarget::Local { to_step_id, .. } => Some(to_step_id),
            _ => None,
        }
    }
}

/// Match absent, `always`, and `true` labels as unconditional.
#[must_use]
pub fn is_unconditional_label(label: Option<&TransitionLabel>) -> bool {
    label.is_none_or(|label| matches!(label.as_str(), "always" | "true"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn transition_variants_round_trip() {
        let step = || StepId::new("next").unwrap();
        let targets = vec![
            TransitionTarget::Local {
                to_step_id: step(),
                condition: None,
                label: None,
            },
            TransitionTarget::CrossWorkflow {
                workflow_id: WorkflowId::new("other").unwrap(),
                entry_step_id: None,
                resume_step_id: Some(step()),
                condition: None,
                label: None,
            },
            TransitionTarget::DynamicWorkflow {
                resume_step_id: Some(step()),
                policy: crate::dynamic::DynamicPolicy {
                    max_iterations: 1,
                    max_nodes: None,
                    allowed_workflows: None,
                    attributes: serde_json::Map::new(),
                },
                condition: None,
                label: None,
            },
            TransitionTarget::Fanout {
                fanout_decl: Box::new(crate::fanout::FanoutDeclaration::default()),
                target_step_id: step(),
                join_step_id: step(),
                external_workflow_id: None,
                condition: None,
                label: None,
            },
        ];
        for target in targets {
            let encoded = serde_json::to_vec(&target).unwrap();
            assert_eq!(
                serde_json::from_slice::<TransitionTarget>(&encoded).unwrap(),
                target
            );
        }
    }
    #[test]
    fn successor_requires_one_unconditional_local_transition() {
        let start = StepId::new("start").unwrap();
        let end = StepId::new("end").unwrap();
        let transition = Transition {
            from_step_id: start.clone(),
            target: TransitionTarget::Local {
                to_step_id: end.clone(),
                condition: None,
                label: None,
            },
        };
        let mut graph = WorkflowGraph {
            steps: vec![start.clone(), end.clone()],
            transitions: vec![transition.clone()],
        };
        assert_eq!(graph.next_unconditional_local(&start), Some(&end));
        graph.transitions.push(transition);
        assert_eq!(graph.next_unconditional_local(&start), None);
    }
}
