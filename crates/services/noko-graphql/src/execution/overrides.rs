//! Conversion and witnessing of host-applied watchdog policy.
use std::collections::BTreeMap;

use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::dispatch::{MonitoredDriver, MonitoredKind},
};
use noko_workflow::{
    model::{
        NodeId, NodeKind, StallRecoveryPolicy, StepId,
        policy::{ResolvedStallPolicy, StallStrategy, resolve_stall_recovery},
    },
    validate::ValidatedWorkflow,
};
use serde_json::{Value, json};

use super::reject;
use super::{ExecutionRejection, StallRecoveryInput, StallStrategyInput};

pub(super) fn parse(input: StallRecoveryInput) -> Result<StallRecoveryPolicy, ExecutionRejection> {
    fn u64_value(value: Option<i32>) -> Result<Option<u64>, ExecutionRejection> {
        value
            .map(|v| {
                u64::try_from(v)
                    .map_err(|_| reject("INVALID_EXECUTION", "Invalid stall recovery value"))
            })
            .transpose()
    }
    fn u32_value(value: Option<i32>) -> Result<Option<u32>, ExecutionRejection> {
        value
            .map(|v| {
                u32::try_from(v)
                    .map_err(|_| reject("INVALID_EXECUTION", "Invalid stall recovery value"))
            })
            .transpose()
    }
    Ok(StallRecoveryPolicy {
        enabled: input.enabled,
        check_interval_seconds: u64_value(input.check_interval_seconds)?,
        stall_threshold_seconds: u64_value(input.stall_threshold_seconds)?,
        nudge_grace_seconds: u64_value(input.nudge_grace_seconds)?,
        strategy: input.strategy.map(|s| match s {
            StallStrategyInput::Nudge => StallStrategy::Nudge,
            StallStrategyInput::Rerun => StallStrategy::Rerun,
        }),
        nudge_prompt: input.nudge_prompt,
        max_nudges: u32_value(input.max_nudges)?,
        max_handover_restarts: u32_value(input.max_handover_restarts)?,
        handover_prompt_template: input.handover_prompt_template,
    })
}

pub(super) fn bindings(
    workflow: &ValidatedWorkflow,
    driver: &DispatchDriver,
    monitored: &MonitoredDriver,
    request: &StallRecoveryPolicy,
) -> Result<BTreeMap<StepId, (NodeId, ResolvedStallPolicy)>, ExecutionRejection> {
    let authored = workflow.definition.authored();
    let mut result = BTreeMap::new();
    for step in &workflow.steps {
        let node = authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .find(|n| n.id == step.step.node_id)
            .ok_or_else(|| reject("INVALID_EXECUTION", "Step node is not configured"))?;
        let route = driver
            .nodes
            .get(&node.id)
            .ok_or_else(|| reject("INVALID_EXECUTION", "Step route is not configured"))?;
        match route {
            DispatchNode::Monitored
                if matches!(
                    node.kind,
                    NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
                ) =>
            {
                let config = monitored.nodes.get(&node.id).ok_or_else(|| {
                    reject("INVALID_EXECUTION", "Monitored node is not configured")
                })?;
                if !matches!(
                    (&node.kind, &config.kind),
                    (NodeKind::Agent(_), MonitoredKind::Agent { .. })
                        | (
                            NodeKind::Command(_) | NodeKind::Container(_),
                            MonitoredKind::Stdio { .. }
                        )
                ) {
                    return Err(reject(
                        "INVALID_EXECUTION",
                        "Monitored executor does not match node",
                    ));
                }
                let policy = resolve_stall_recovery(
                    authored.defaults.stall_recovery.as_ref(),
                    node.stall_recovery.as_ref(),
                    step.step.stall_recovery.as_ref(),
                    Some(request),
                );
                result.insert(step.step.id.clone(), (node.id.clone(), policy));
            }
            DispatchNode::Placed { .. }
                if matches!(
                    node.kind,
                    NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
                ) =>
            {
                return Err(reject(
                    "UNSUPPORTED_OVERRIDE",
                    "Placed watchdog override is not supported",
                ));
            }
            DispatchNode::Monitored => {
                return Err(reject(
                    "INVALID_EXECUTION",
                    "Monitored route does not match node",
                ));
            }
            _ if matches!(
                node.kind,
                NodeKind::Agent(_) | NodeKind::Command(_) | NodeKind::Container(_)
            ) =>
            {
                return Err(reject(
                    "INVALID_EXECUTION",
                    "Monitored node route does not match node",
                ));
            }
            _ => {}
        }
    }
    if result.is_empty() {
        return Err(reject(
            "UNSUPPORTED_OVERRIDE",
            "No monitored route supports the watchdog override",
        ));
    }
    Ok(result)
}

pub(super) fn witness(bindings: &BTreeMap<StepId, (NodeId, ResolvedStallPolicy)>) -> Value {
    let mut entries = serde_json::Map::new();
    for (step, (node, p)) in bindings {
        entries.insert(
            step.as_str().to_owned(),
            json!({
                "node": node.as_str(), "enabled": p.enabled,
                "checkIntervalSeconds": p.check_interval_seconds,
                "stallThresholdSeconds": p.stall_threshold_seconds,
                "nudgeGraceSeconds": p.nudge_grace_seconds,
                "strategy": p.strategy, "nudgePrompt": p.nudge_prompt,
                "maxNudges": p.max_nudges, "maxHandoverRestarts": p.max_handover_restarts,
                "handoverPromptTemplate": p.handover_prompt_template,
            }),
        );
    }
    Value::Object(entries)
}
