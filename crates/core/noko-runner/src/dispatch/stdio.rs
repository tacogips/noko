//! Policy-gated monitored standard I/O attempt dispatch.

use std::{sync::Arc, time::Duration};

use noko_clock::{Clock, InstantUtc};
use noko_loop::{
    Policies,
    policy::{PolicyViolation, StepPolicyInput, evaluate_step},
};
use noko_session::{AdapterError, NodeOutcome, NodePayload};
use tokio_util::sync::CancellationToken;

use crate::{
    attempt::{AttemptResult, TeardownOptions, supervise_attempt, verify_failed_completion},
    dispatch::{AttemptExecutionContext, MonitoredStdioExecutor},
};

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
