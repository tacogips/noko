use crate::{Jitter, MAX_DURATION_MS, apply_jitter_ms, cap_delay_ms, sat_mul_pow2_ms};
use std::time::Duration;

/// Policy for retrying operations.
#[derive(Debug, Clone)]
pub struct RetryPolicy {
    pub max_attempts: u32,
    pub base_delay: Duration,
    pub max_delay: Option<Duration>,
    pub max_elapsed: Option<Duration>,
    pub max_exponent: u32,
    pub jitter: Jitter,
}

/// Classification of a failed operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Verdict {
    pub retryable: bool,
    pub retry_after: Option<Duration>,
}
/// Why execution stopped; Succeeded also denotes permission to retry in policy decisions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopReason {
    NotStarted,
    NonRetryable,
    RetryDisabled,
    RetryExhausted,
    MethodNotRetryable,
    Canceled,
    Succeeded,
}
/// Request and completed sleep accounting.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryStats {
    pub request_attempts: u32,
    pub retry_attempts: u32,
    pub backoff_total: Duration,
    pub stop_reason: StopReason,
}
/// An operation never started or returned its last error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RetryError<E> {
    NotStarted,
    Operation(E),
}

pub(crate) fn millis(d: Duration) -> u64 {
    d.as_millis().min(u128::from(MAX_DURATION_MS)) as u64
}

impl RetryPolicy {
    /// Number of requests, including the initial request.
    pub fn attempts(&self) -> u32 {
        self.max_attempts.max(1)
    }
    /// Exponential delay with jitter, in milliseconds.
    pub fn backoff_ms(&self, attempt: u32) -> u64 {
        let exponent = if self.max_exponent == 0 {
            attempt
        } else {
            attempt.min(self.max_exponent)
        };
        let cap = self.max_delay.map(millis);
        let base = cap_delay_ms(cap, sat_mul_pow2_ms(millis(self.base_delay), exponent));
        cap_delay_ms(cap, apply_jitter_ms(base, attempt, &self.jitter))
    }
    /// Exponential delay with jitter.
    pub fn backoff(&self, attempt: u32) -> Duration {
        Duration::from_millis(self.backoff_ms(attempt))
    }
    /// Cap a Retry-After value, in milliseconds.
    pub fn retry_after_delay_ms(&self, ra_ms: u64) -> u64 {
        cap_delay_ms(self.max_delay.map(millis), ra_ms)
    }
    /// Decide whether to retry, with integer millisecond inputs.
    ///
    /// A retry whose delay (backoff or Retry-After) would end after a positive
    /// `max_elapsed` is refused as [`StopReason::RetryExhausted`]; delays are never
    /// shortened to fit.
    pub fn next_ms(
        &self,
        attempt: u32,
        idempotent: bool,
        verdict: &Verdict,
        elapsed_ms: u64,
    ) -> (u64, StopReason) {
        self.next_inner(attempt, idempotent, verdict, u128::from(elapsed_ms))
    }
    fn next_inner(
        &self,
        attempt: u32,
        idempotent: bool,
        verdict: &Verdict,
        elapsed_ms: u128,
    ) -> (u64, StopReason) {
        let exhausted = StopReason::RetryExhausted;
        if !verdict.retryable {
            return (0, StopReason::NonRetryable);
        }
        if !idempotent {
            return (0, StopReason::MethodNotRetryable);
        }
        if self.attempts() == 1 {
            return (0, StopReason::RetryDisabled);
        }
        if u64::from(attempt) + 1 >= u64::from(self.attempts()) {
            return (0, exhausted);
        }
        let limit = self.max_elapsed.map(|d| d.as_millis()).filter(|v| *v > 0);
        if limit.is_some_and(|v| elapsed_ms >= v) {
            return (0, exhausted);
        }
        let delay = match verdict.retry_after {
            Some(ra) => self.retry_after_delay_ms(millis(ra)),
            None => self.backoff_ms(attempt),
        };
        if limit.is_some_and(|v| elapsed_ms + u128::from(delay) > v) {
            return (0, exhausted);
        }
        (delay, StopReason::Succeeded)
    }
    /// Decide whether to retry, returning a duration and stop reason.
    pub fn next(
        &self,
        attempt: u32,
        idempotent: bool,
        verdict: &Verdict,
        elapsed: Duration,
    ) -> (Duration, StopReason) {
        let (ms, reason) = self.next_inner(attempt, idempotent, verdict, elapsed.as_millis());
        (Duration::from_millis(ms), reason)
    }
}
