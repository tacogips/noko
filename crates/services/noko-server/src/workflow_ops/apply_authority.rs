//! Provenance checks for inputs to the host-only apply operation.
use super::unauthorized;
use noko_registry::definition::document::Document;
use noko_session::{
    AdapterError, ExecutionId, ExecutionStatus, MessageDeliveryKind, MessageLifecycleStatus,
    SessionSnapshot,
};
use noko_workflow::model::{NodeKind, StepId, TransitionTarget, WorkflowDefinition};
use serde_json::Value;

/// Inputs derived exclusively from accepted, delivered same-session messages.
pub(super) struct ApplyInputs<'a> {
    pub context_step: String,
    pub context_node: String,
    pub context: &'a Value,
    pub proposal: &'a Value,
}

/// Resolve the unique context and proposer inputs against the admitted graph.
pub(super) fn resolve<'a>(
    document: &'a Document,
    snapshot: &'a SessionSnapshot,
    apply_step: &StepId,
    execution: &ExecutionId,
) -> Result<ApplyInputs<'a>, AdapterError> {
    let (inputs, context_index, proposal_index) = resolve_inputs(document, snapshot, apply_step)?;
    let current = snapshot
        .executions
        .iter()
        .position(|step| {
            &step.execution_id == execution
                && &step.step_id == apply_step
                && step.attempt == 1
                && step.status == ExecutionStatus::Running
        })
        .ok_or_else(unauthorized)?;
    if context_index >= proposal_index
        || proposal_index >= current
        || current + 1 != snapshot.executions.len()
    {
        return Err(unauthorized());
    }
    Ok(inputs)
}

fn resolve_inputs<'a>(
    document: &'a Document,
    snapshot: &'a SessionSnapshot,
    apply_step: &StepId,
) -> Result<(ApplyInputs<'a>, usize, usize), AdapterError> {
    let workflow = &document.runtime.workflow;
    let graph = WorkflowDefinition::materialize(workflow.clone()).map_err(|_| unauthorized())?;
    let apply = graph
        .steps()
        .iter()
        .find(|step| &step.id == apply_step)
        .ok_or_else(unauthorized)?;
    if !workflow
        .nodes
        .iter()
        .chain(&workflow.node_registry)
        .any(|node| {
            node.id == apply.node_id
                && match &node.kind {
                    NodeKind::Plugin(plugin) => {
                        plugin.plugin_id.as_str() == "noko/improve-workflow-apply"
                    }
                    NodeKind::Registry(registry) => {
                        registry.plugin.as_ref().is_some_and(|plugin| {
                            plugin.plugin_id.as_str() == "noko/improve-workflow-apply"
                        })
                    }
                    _ => false,
                }
        })
    {
        return Err(unauthorized());
    }
    let contexts: Vec<_> = graph
        .steps()
        .iter()
        .filter(|step| {
            workflow
                .nodes
                .iter()
                .chain(&workflow.node_registry)
                .any(|node| {
                    node.id == step.node_id
                        && match &node.kind {
                            NodeKind::Plugin(plugin) => {
                                plugin.plugin_id.as_str() == "noko/improve-workflow-context"
                            }
                            NodeKind::Registry(registry) => {
                                registry.plugin.as_ref().is_some_and(|plugin| {
                                    plugin.plugin_id.as_str() == "noko/improve-workflow-context"
                                })
                            }
                            _ => false,
                        }
                })
        })
        .collect();
    if contexts.len() != 1 {
        return Err(unauthorized());
    }
    let context = contexts[0];
    let incoming: Vec<_> = graph
        .transitions()
        .iter()
        .filter_map(|transition| match &transition.target {
            TransitionTarget::Local { to_step_id, .. } if to_step_id == apply_step => {
                Some(&transition.from_step_id)
            }
            _ => None,
        })
        .collect();
    if incoming.len() != 1 || *incoming[0] == context.id {
        return Err(unauthorized());
    }
    let proposer = incoming[0];
    let context_edges = graph
        .transitions()
        .iter()
        .filter(|transition| {
            transition.from_step_id == context.id
                && matches!(&transition.target,
            TransitionTarget::Local { to_step_id, .. } if to_step_id == proposer)
        })
        .count();
    if context_edges != 1 {
        return Err(unauthorized());
    }
    let find = |source: &StepId, target: &StepId| -> Result<(&Value, usize), AdapterError> {
        let matching: Vec<_> = snapshot
            .messages
            .iter()
            .filter(|message| {
                &message.to_step_id == target
                    && message.lifecycle_status == MessageLifecycleStatus::Delivered
                    && message.delivery_kind == MessageDeliveryKind::Direct
            })
            .collect();
        if matching.len() != 1 || &matching[0].from_step_id != source {
            return Err(unauthorized());
        }
        let message = matching[0];
        let (index, step) = snapshot
            .executions
            .iter()
            .enumerate()
            .find(|(_, step)| step.execution_id == message.source_step_execution_id)
            .ok_or_else(unauthorized)?;
        if &step.step_id != source
            || step.attempt != 1
            || step.status != ExecutionStatus::Completed
            || step.accepted_output.as_ref() != Some(&message.payload)
            || step.output_digest.as_deref()
                != Some(noko_runner::runner::rerun::history::commitment(&message.payload).as_str())
        {
            return Err(unauthorized());
        }
        Ok((&message.payload, index))
    };
    let (context_value, context_index) = find(&context.id, proposer)?;
    let (proposal_value, proposal_index) = find(proposer, apply_step)?;
    Ok((
        ApplyInputs {
            context_step: context.id.to_string(),
            context_node: context.node_id.to_string(),
            context: context_value,
            proposal: proposal_value,
        },
        context_index,
        proposal_index,
    ))
}

pub(super) struct PendingApply<'a> {
    pub inputs: ApplyInputs<'a>,
    pub apply_step: StepId,
    pub apply_execution: ExecutionId,
    pub proposer_execution: ExecutionId,
}

pub(super) fn resolve_pending<'a>(
    document: &'a Document,
    snapshot: &'a SessionSnapshot,
) -> Result<PendingApply<'a>, AdapterError> {
    if !snapshot.status.is_terminal() {
        return Err(unauthorized());
    }
    let graph = WorkflowDefinition::materialize(document.runtime.workflow.clone())
        .map_err(|_| unauthorized())?;
    let workflow = &document.runtime.workflow;
    let steps: Vec<_> = graph
        .steps()
        .iter()
        .filter(|step| {
            workflow
                .nodes
                .iter()
                .chain(&workflow.node_registry)
                .any(|node| {
                    node.id == step.node_id
                        && match &node.kind {
                            NodeKind::Plugin(plugin) => {
                                plugin.plugin_id.as_str() == "noko/improve-workflow-apply"
                            }
                            NodeKind::Registry(registry) => {
                                registry.plugin.as_ref().is_some_and(|p| {
                                    p.plugin_id.as_str() == "noko/improve-workflow-apply"
                                })
                            }
                            _ => false,
                        }
                })
        })
        .collect();
    if steps.len() != 1 {
        return Err(unauthorized());
    }
    let apply_step = &steps[0].id;
    let last = snapshot.executions.last().ok_or_else(unauthorized)?;
    if &last.step_id != apply_step
        || last.attempt != 1
        || !matches!(
            last.status,
            ExecutionStatus::Failed | ExecutionStatus::Cancelled
        )
    {
        return Err(unauthorized());
    }
    let (inputs, context_index, proposal_index) = resolve_inputs(document, snapshot, apply_step)?;
    if context_index >= proposal_index || proposal_index + 1 > snapshot.executions.len() - 1 {
        return Err(unauthorized());
    }
    Ok(PendingApply {
        inputs,
        apply_step: apply_step.clone(),
        apply_execution: last.execution_id.clone(),
        proposer_execution: snapshot.executions[proposal_index].execution_id.clone(),
    })
}

#[cfg(test)]
#[path = "apply_authority_tests.rs"]
mod tests;
