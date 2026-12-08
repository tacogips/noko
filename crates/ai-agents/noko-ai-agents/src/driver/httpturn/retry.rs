use crate::core::RetryPolicy;
use http::{HeaderMap, header::RETRY_AFTER};
use noko_clock::InstantUtc;
use noko_httpx::{RetryAfterAbove, parse_retry_after};
use std::{sync::Arc, time::Duration};

/// Longest `Retry-After` that is waited out. A longer demand ends the attempts.
pub const MAX_RETRY_AFTER: Duration = Duration::from_secs(60);

/// Statuses by which a server refuses a request without processing it, so the
/// same request may be sent again. Every other status is never replayed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryableStatus {
    /// HTTP 429.
    RateLimited,
    /// HTTP 503.
    Unavailable,
    /// HTTP 529.
    Overloaded,
}
impl RetryableStatus {
    pub const fn from_status(status: u16) -> Option<Self> {
        match status {
            429 => Some(Self::RateLimited),
            503 => Some(Self::Unavailable),
            529 => Some(Self::Overloaded),
            _ => None,
        }
    }
}

/// Delay before replaying a refused request: the jittered backoff, but never
/// earlier than `Retry-After` asks. `None` means the server asked for a longer
/// wait than [`MAX_RETRY_AFTER`], so the response is returned instead.
///
/// `sample` is a uniform value in `0.0..=1.0` selecting between half of the
/// backoff delay and the whole of it.
pub fn status_retry_delay(
    policy: &RetryPolicy,
    attempt_index: u32,
    headers: &HeaderMap,
    now: InstantUtc,
    sample: f64,
) -> Option<Duration> {
    let jittered = Duration::from_millis(noko_retry::apply_jitter_ms(
        backoff_delay_ms(policy, attempt_index),
        attempt_index,
        &noko_retry::Jitter::Uniform {
            lo_bps: 5_000,
            hi_bps: 10_000,
            sample: Arc::new(move || sample),
        },
    ));
    let parse = |above| parse_retry_after(headers, now, MAX_RETRY_AFTER, above);
    let asked = match parse(RetryAfterAbove::RejectAbove) {
        Some(delay) => delay,
        // Present and readable, but above the bound.
        None if headers.contains_key(RETRY_AFTER)
            && parse(RetryAfterAbove::ClampAbove).is_some() =>
        {
            return None;
        }
        None => Duration::ZERO,
    };
    Some(jittered.max(asked))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchStage {
    BeforeSend,
    Sending,
    Response,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryDecision {
    Retry,
    Stop,
    Unknown,
}
pub fn decide(stage: DispatchStage, bytes_written: bool, safe_method: bool) -> RetryDecision {
    if bytes_written {
        RetryDecision::Unknown
    } else if stage == DispatchStage::Response || !safe_method {
        RetryDecision::Stop
    } else {
        RetryDecision::Retry
    }
}
pub fn map_httpx_stage(stage: noko_httpx::Stage) -> DispatchStage {
    match stage {
        noko_httpx::Stage::None
        | noko_httpx::Stage::Dns
        | noko_httpx::Stage::Connect
        | noko_httpx::Stage::Tls => DispatchStage::BeforeSend,
        noko_httpx::Stage::RequestWriting | noko_httpx::Stage::RequestWritten => {
            DispatchStage::Sending
        }
        noko_httpx::Stage::Response => DispatchStage::Response,
    }
}
pub fn backoff_delay_ms(policy: &RetryPolicy, attempt_index: u32) -> u64 {
    let policy = policy.clamped();
    noko_retry::cap_delay_ms(
        Some(policy.max_delay_ms),
        noko_retry::sat_mul_pow2_ms(policy.initial_delay_ms, attempt_index.saturating_sub(1)),
    )
}
