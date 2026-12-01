//! Monitored agent attempt dispatch.

use std::{sync::Arc, time::Duration};

use noko_clock::{Clock, InstantUtc};
use noko_session::{AdapterError, NodeOutcome, NodePayload, ToolPolicyPreset};
use tokio_util::sync::CancellationToken;

use crate::{
    attempt::{AttemptResult, TeardownOptions, supervise_attempt, verify_failed_completion},
    dispatch::{AttemptExecutionContext, MonitoredNodeAdapter},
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
