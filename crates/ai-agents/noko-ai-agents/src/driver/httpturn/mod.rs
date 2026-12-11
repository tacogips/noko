//! HTTP transport with conservative retry and bounded SSE framing.
mod retry;
mod sse;
mod transport;
use crate::core::RetryPolicy;
use noko_clock::Clock;
use noko_redact::Redactor;
pub use retry::*;
pub use sse::*;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
pub use transport::*;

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
                wait(&policy, attempt, clock, cancel).await?
            }
            other => return other,
        }
    }
    unreachable!()
}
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
                wait(&policy, attempt, clock, cancel).await?
            }
            other => return other,
        }
    }
    unreachable!()
}
fn retryable(error: &TransportFailure, safe: bool) -> bool {
    matches!(error, TransportFailure::Transport { stage, bytes_written, .. } if decide(*stage, *bytes_written, safe) == RetryDecision::Retry)
}
async fn wait(
    policy: &RetryPolicy,
    attempt: u32,
    clock: &dyn Clock,
    cancel: &CancellationToken,
) -> Result<(), TransportFailure> {
    tokio::select! { biased; () = cancel.cancelled() => Err(TransportFailure::Cancelled), () = clock.sleep(Duration::from_millis(backoff_delay_ms(policy, attempt))) => Ok(()) }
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
