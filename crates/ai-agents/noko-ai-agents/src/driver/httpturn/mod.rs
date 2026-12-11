//! HTTP transport with conservative retry and bounded SSE framing.
mod retry;
mod sse;
mod transport;
use crate::core::RetryPolicy;
use http::HeaderMap;
use noko_clock::Clock;
use noko_redact::Redactor;
pub use retry::*;
pub use sse::*;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
pub use transport::*;

/// Send with bounded replay of verified pre-dispatch failures of a retry-safe
/// method. A received response is never replayed.
pub async fn execute_buffered_with_retry(
    transport: &dyn StreamingHttpTransport,
    req: HttpRequest,
    max_body_bytes: u64,
    safe_method: bool,
    policy: RetryPolicy,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<BufferedHttpResponse, TransportFailure> {
    let policy = policy.clamped();
    for attempt in 1..=policy.max_attempts {
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        let result = transport
            .send_buffered(req.clone(), max_body_bytes, cancel)
            .await;
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        match result {
            Err(ref error) if attempt < policy.max_attempts && retryable(error, safe_method) => {
                wait(backoff(&policy, attempt), clock, cancel).await?
            }
            other => return other,
        }
    }
    unreachable!()
}
/// Streaming send used by vendor generation turns. Beyond the pre-dispatch
/// replay of [`execute_buffered_with_retry`], a retry-safe request refused with
/// a [`RetryableStatus`] is sent again, before any body has been consumed.
pub async fn execute_streaming_with_retry(
    transport: &dyn StreamingHttpTransport,
    req: HttpRequest,
    safe_method: bool,
    policy: RetryPolicy,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<StreamingHttpResponse, TransportFailure> {
    let policy = policy.clamped();
    for attempt in 1..=policy.max_attempts {
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        let result = transport.send_streaming(req.clone(), cancel).await;
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        match result {
            Err(ref error) if attempt < policy.max_attempts && retryable(error, safe_method) => {
                wait(backoff(&policy, attempt), clock, cancel).await?
            }
            Ok(response) if attempt < policy.max_attempts && safe_method => {
                match refusal_delay(&policy, attempt, response.status, &response.headers, clock) {
                    Some(delay) => wait(delay, clock, cancel).await?,
                    None => return Ok(response),
                }
            }
            other => return other,
        }
    }
    unreachable!()
}
fn retryable(error: &TransportFailure, safe: bool) -> bool {
    matches!(error, TransportFailure::Transport { stage, bytes_written, .. } if decide(*stage, *bytes_written, safe) == RetryDecision::Retry)
}
fn backoff(policy: &RetryPolicy, attempt: u32) -> Duration {
    Duration::from_millis(backoff_delay_ms(policy, attempt))
}
fn refusal_delay(
    policy: &RetryPolicy,
    attempt: u32,
    status: u16,
    headers: &HeaderMap,
    clock: &dyn Clock,
) -> Option<Duration> {
    RetryableStatus::from_status(status)?;
    // The low 32 bits of a v4 UUID are random.
    let random = uuid::Uuid::new_v4().as_u128() as u32;
    let sample = f64::from(random) / f64::from(u32::MAX);
    status_retry_delay(policy, attempt, headers, clock.now(), sample)
}
async fn wait(
    delay: Duration,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<(), TransportFailure> {
    tokio::select! { biased; () = cancel.cancelled() => Err(TransportFailure::Cancelled), () = clock.sleep(delay) => Ok(()) }
}
pub async fn read_error_excerpt(
    mut body: HttpBodyStream,
    redactor: &Redactor,
    cancel: &CancellationToken,
) -> Result<String, TransportFailure> {
    let mut data = Vec::new();
    while data.len() < 65_536 {
        let chunk = tokio::select! { biased; () = cancel.cancelled() => return Err(TransportFailure::Cancelled), result = sse::next_chunk(&mut body) => result? };
        let Some(chunk) = chunk else {
            break;
        };
        let count = chunk.len().min(65_536 - data.len());
        data.extend_from_slice(&chunk[..count]);
    }
    Ok(redactor
        .scrub_response(&String::from_utf8_lossy(&data))
        .unwrap_or_default()
        .chars()
        .take(500)
        .collect())
}
