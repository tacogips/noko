use crate::policy::millis;
use crate::{RetryError, RetryPolicy, RetryStats, StopReason, Verdict, sat_add_ms};
use noko_clock::Clock;
use std::{future::Future, time::Duration};
use tokio_util::sync::CancellationToken;

/// Execute an operation until success, a policy stop, or cancellation during backoff.
pub async fn execute<T, E, F, Fut>(
    clock: &dyn Clock,
    cancel: CancellationToken,
    policy: &RetryPolicy,
    idempotent: bool,
    classify: impl Fn(&E) -> Verdict,
    mut op: F,
) -> (Result<T, RetryError<E>>, RetryStats)
where
    F: FnMut(u32) -> Fut,
    Fut: Future<Output = Result<T, E>>,
{
    let mut stats = RetryStats {
        request_attempts: 0,
        retry_attempts: 0,
        backoff_total: Duration::ZERO,
        stop_reason: StopReason::NotStarted,
    };
    if cancel.is_cancelled() {
        return (Err(RetryError::NotStarted), stats);
    }
    let start = clock.now();
    for attempt in 0..policy.attempts() {
        stats.request_attempts += 1;
        stats.retry_attempts = stats.request_attempts - 1;
        match op(attempt).await {
            Ok(value) => {
                stats.stop_reason = StopReason::Succeeded;
                return (Ok(value), stats);
            }
            Err(error) => {
                let elapsed = clock
                    .now()
                    .signed_duration_since(start)
                    .to_std()
                    .unwrap_or(Duration::ZERO);
                let (delay, reason) = policy.next(attempt, idempotent, &classify(&error), elapsed);
                if reason != StopReason::Succeeded {
                    stats.stop_reason = reason;
                    return (Err(RetryError::Operation(error)), stats);
                }
                tokio::select! {
                    biased;
                    _ = cancel.cancelled() => { stats.stop_reason = StopReason::Canceled; return (Err(RetryError::Operation(error)), stats); }
                    _ = clock.sleep(delay) => {}
                }
                stats.backoff_total =
                    Duration::from_millis(sat_add_ms(millis(stats.backoff_total), millis(delay)));
            }
        }
    }
    unreachable!("policy always permits at least one attempt and stops at its limit")
}
