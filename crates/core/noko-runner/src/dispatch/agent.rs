//! Monitored agent attempt dispatch.

use std::{sync::Arc, time::Duration};

use noko_clock::{Clock, InstantUtc};
use noko_session::{
    AdapterError, NodeOutcome, NodePayload, SessionSnapshot, ToolPolicyPreset, resolve_prompt_input,
};
use noko_workflow::model::StepId;
use tokio_util::sync::CancellationToken;

use crate::{
    attempt::{AttemptResult, TeardownOptions, supervise_attempt, verify_failed_completion},
    dispatch::{AttemptExecutionContext, MonitoredNodeAdapter},
    runner::execution::EVIDENCE_PATH_KEY,
};

/// Inputs owned by one monitored agent attempt.
pub struct AgentAttempt {
    pub adapter: Arc<dyn MonitoredNodeAdapter>,
    pub payload: NodePayload,
    pub context: AttemptExecutionContext,
    pub clock: Arc<dyn Clock>,
    pub parent_cancel: CancellationToken,
    pub deadline: Option<InstantUtc>,
    pub watchdog_claim: CancellationToken,
    pub teardown_timeout: Duration,
    pub force_read_only: bool,
}

/// Key under which an agent payload receives the dispatching step's prompt input.
pub const STEP_INPUT_KEY: &str = "stepInput";

/// Attach the step's prompt input to an object-shaped agent payload.
///
/// A tracked fanout branch also receives `fanoutChangeEvidencePath`, the record
/// captured before this attempt.
///
/// Adapters with a null payload (scripted and brokered backends) are unchanged.
#[must_use]
pub fn with_step_input(
    payload: &NodePayload,
    snapshot: &SessionSnapshot,
    step: &StepId,
) -> NodePayload {
    let mut result = payload.clone();
    if let Some(input) = result.input.as_object_mut()
        && let Ok(mut step_input) = resolve_prompt_input(snapshot, step)
    {
        let evidence = snapshot
            .executions
            .iter()
            .rev()
            .find(|execution| &execution.step_id == step)
            .and_then(|execution| execution.input_snapshot.get(EVIDENCE_PATH_KEY));
        if let Some(path) = evidence
            && let Some(variables) = step_input
                .get_mut("requestVariables")
                .and_then(serde_json::Value::as_object_mut)
        {
            variables.insert(EVIDENCE_PATH_KEY.into(), path.clone());
        }
        input.insert(STEP_INPUT_KEY.into(), step_input);
    }
    result
}

/// Produce an execution copy without mutating the original node definition.
#[must_use]
pub fn execution_payload(payload: &NodePayload, force_read_only: bool) -> NodePayload {
    let mut result = payload.clone();
    if force_read_only && result.tool_policy.preset == ToolPolicyPreset::Default {
        result.tool_policy.preset = ToolPolicyPreset::ReadOnly;
    }
    result
}

/// Execute a monitored agent in the structured attempt supervisor.
pub async fn execute_agent(
    attempt: AgentAttempt,
) -> AttemptResult<Result<NodeOutcome, AdapterError>> {
    let payload = execution_payload(&attempt.payload, attempt.force_read_only);
    let policy = attempt.adapter.teardown_policy();
    let adapter = attempt.adapter;
    let mut context = attempt.context;
    context.teardown_timeout = attempt.teardown_timeout;
    let execution_context = context.clone();
    let mut result = supervise_attempt(
        attempt.clock.clone(),
        attempt.parent_cancel,
        context.clone(),
        attempt.deadline,
        attempt.watchdog_claim,
        TeardownOptions {
            policy: policy.clone(),
            timeout: attempt.teardown_timeout,
        },
        async move {
            adapter
                .execute_monitored(&payload, &execution_context)
                .await
        },
    )
    .await;
    verify_failed_completion(
        &mut result,
        &policy,
        attempt.clock.as_ref(),
        &context,
        attempt.teardown_timeout,
    )
    .await;
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_session::ToolPolicy;
    use serde_json::json;

    #[test]
    fn read_only_changes_only_execution_copy_and_does_not_loosen_deny_all() {
        let payload = NodePayload {
            input: json!({"a": 1}),
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::Default,
            },
        };
        assert_eq!(
            execution_payload(&payload, true).tool_policy.preset,
            ToolPolicyPreset::ReadOnly
        );
        assert_eq!(payload.tool_policy.preset, ToolPolicyPreset::Default);
        let denied = NodePayload {
            tool_policy: ToolPolicy {
                preset: ToolPolicyPreset::DenyAll,
            },
            ..payload
        };
        assert_eq!(
            execution_payload(&denied, true).tool_policy.preset,
            ToolPolicyPreset::DenyAll
        );
    }
}
