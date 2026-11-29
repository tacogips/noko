//! Pure handover packet preparation helpers.
use noko_workflow::model::{StepId, TransitionTarget, WorkflowGraph};
use serde::Serialize;
use serde_json::{Map, Value};
use std::collections::{HashSet, VecDeque};

/// Maximum serialized handover packet size in bytes.
pub const PACKET_MAX_BYTES: usize = 4 * 1024 * 1024;

/// Remove internal handover variables and return the preferred history contract.
/// The caller must redact the returned values before persisting or publishing them.
#[must_use]
pub fn prepare_variables(variables: &Map<String, Value>) -> (Map<String, Value>, Option<Value>) {
    let mut clean = variables.clone();
    for name in ["handover", "nokoTask", "rielaTask"] {
        clean.remove(name);
    }
    let history = variables
        .get("_nokoHistoryContract")
        .or_else(|| variables.get("_rielaHistoryContract"))
        .cloned();
    (clean, history)
}

/// Traverse reachable local steps breadth-first, including the resume step once.
/// Cross-workflow targets are not interpreted as local steps.
#[must_use]
pub fn remaining_steps(graph: &WorkflowGraph, resume_step: &StepId) -> Vec<StepId> {
    if !graph.steps.contains(resume_step) {
        return Vec::new();
    }
    let mut seen = HashSet::new();
    let mut queue = VecDeque::from([resume_step.clone()]);
    let mut result = Vec::new();
    while let Some(step) = queue.pop_front() {
        if !seen.insert(step.clone()) {
            continue;
        }
        for transition in graph.out_transitions(&step) {
            match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => {
                    if graph.steps.contains(to_step_id) && !seen.contains(to_step_id) {
                        queue.push_back(to_step_id.clone());
                    }
                }
                TransitionTarget::Fanout {
                    target_step_id,
                    join_step_id,
                    external_workflow_id: None,
                    ..
                } => {
                    for next in [target_step_id, join_step_id] {
                        if graph.steps.contains(next) && !seen.contains(next) {
                            queue.push_back(next.clone());
                        }
                    }
                }
                _ => {}
            }
        }
        result.push(step);
    }
    result
}

/// Serialize a packet and reject it if its encoded size exceeds the hard cap.
pub fn bounded_packet_bytes(packet: &impl Serialize) -> Result<Vec<u8>, PacketSizeError> {
    let bytes = serde_json::to_vec(packet).map_err(PacketSizeError::Serialize)?;
    if bytes.len() > PACKET_MAX_BYTES {
        return Err(PacketSizeError::TooLarge { size: bytes.len() });
    }
    Ok(bytes)
}

/// Packet serialization or size failure.
#[derive(Debug, thiserror::Error)]
pub enum PacketSizeError {
    #[error("handover packet serialization failed: {0}")]
    Serialize(#[source] serde_json::Error),
    #[error("handover packet is too large: {size} bytes")]
    TooLarge { size: usize },
}
