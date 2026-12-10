//! Policy-gated monitored standard I/O attempt dispatch.

use std::{sync::Arc, time::Duration};

use noko_clock::{Clock, InstantUtc};
use noko_loop::{
    Policies,
    policy::{PolicyViolation, StepPolicyInput, evaluate_step},
};
use noko_session::{AdapterError, NodeOutcome, NodePayload, SessionSnapshot};
use noko_workflow::{model::NodeKind, validate::ValidatedStep};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use crate::{
    attempt::{AttemptResult, TeardownOptions, supervise_attempt, verify_failed_completion},
    dispatch::{
        AttemptExecutionContext, MonitoredStdioExecutor,
        agent::{STEP_INPUT_KEY, with_step_input},
    },
};

/// Reserved key of the [`no_output`] completion. A node may not publish it.
pub const NO_OUTPUT_KEY: &str = "$nokoStdioNoOutput";

/// The completion of a standard I/O node that wrote no output record. As in
/// Riela, the step completes without a payload, a schema check or a route.
#[must_use]
pub fn no_output() -> Value {
    json!({ NO_OUTPUT_KEY: true })
}

/// Whether `output` is the [`no_output`] completion.
#[must_use]
pub fn is_no_output(output: &Value) -> bool {
    output == &no_output()
}

/// Whether a node of this kind runs as a standard I/O process, and so may
/// complete with [`no_output`].
#[must_use]
pub fn is_stdio_node(kind: &NodeKind, payload: Option<&Value>) -> bool {
    match kind {
        NodeKind::Command(_) | NodeKind::Container(_) => true,
        NodeKind::Registry(reference) => {
            reference.plugin.is_none()
                && matches!(
                    payload
                        .and_then(|payload| payload.get("nodeType"))
                        .and_then(Value::as_str),
                    Some("command" | "container")
                )
        }
        _ => false,
    }
}

/// The payload dispatched to a standard I/O executor. One that wants the step
/// input receives the prompt input, extended with the identity its invocation
/// envelope names.
#[must_use]
pub fn stdio_payload(
    executor: &dyn MonitoredStdioExecutor,
    payload: &NodePayload,
    snapshot: &SessionSnapshot,
    step: &ValidatedStep,
) -> NodePayload {
    if !executor.wants_step_input() {
        return payload.clone();
    }
    let (step, node) = (&step.step.id, &step.step.node_id);
    let mut result = with_step_input(payload, snapshot, step);
    if let Some(input) = result
        .input
        .get_mut(STEP_INPUT_KEY)
        .and_then(Value::as_object_mut)
    {
        let index = snapshot
            .executions
            .iter()
            .filter(|execution| &execution.step_id == step)
            .count()
            .max(1);
        input.insert("workflowId".into(), json!(snapshot.workflow_id));
        input.insert("nodeId".into(), json!(node));
        input.insert("executionIndex".into(), json!(index));
    }
    result
}

/// Inputs owned by one standard I/O attempt.
pub struct StdioAttempt {
    pub executor: Arc<dyn MonitoredStdioExecutor>,
    pub payload: NodePayload,
    pub context: AttemptExecutionContext,
    pub clock: Arc<dyn Clock>,
    pub parent_cancel: CancellationToken,
    pub deadline: Option<InstantUtc>,
    pub watchdog_claim: CancellationToken,
    pub teardown_timeout: Duration,
}

/// Apply nested-process, write-root, backend and other policy before execution.
pub async fn execute_stdio(
    policy: &Policies,
    input: &StepPolicyInput,
    attempt: StdioAttempt,
) -> Result<AttemptResult<Result<NodeOutcome, AdapterError>>, Vec<PolicyViolation>> {
    let violations = evaluate_step(policy, input);
    if !violations.is_empty() {
        return Err(violations);
    }
    let teardown = attempt.executor.teardown_policy();
    let executor = attempt.executor;
    let payload = attempt.payload;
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
            policy: teardown.clone(),
            timeout: attempt.teardown_timeout,
        },
        async move {
            executor
                .execute_stdio_monitored(&payload, &execution_context)
                .await
        },
    )
    .await;
    verify_failed_completion(
        &mut result,
        &teardown,
        attempt.clock.as_ref(),
        &context,
        attempt.teardown_timeout,
    )
    .await;
    Ok(result)
}
