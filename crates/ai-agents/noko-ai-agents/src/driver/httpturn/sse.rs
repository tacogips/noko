use super::{HttpBodyStream, TransportFailure};
use bytes::Bytes;
use http_body_util::BodyExt;
use noko_clock::Clock;
use std::time::Duration;
use tokio_util::sync::CancellationToken;
pub const MAX_SSE_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const SSE_IDLE_TIMEOUT: Duration = Duration::from_secs(60);
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseEvent {
    pub event: Option<String>,
    pub data: String,
}
pub(crate) async fn next_chunk(
    body: &mut HttpBodyStream,
) -> Result<Option<Bytes>, TransportFailure> {
    match body {
        HttpBodyStream::Chunks(rx) => rx
            .recv()
            .await
            .transpose()
            .map_err(TransportFailure::BodyIo),
        HttpBodyStream::Incoming(body) => loop {
            match body.frame().await {
                None => return Ok(None),
                Some(Err(e)) => return Err(TransportFailure::BodyIo(e.to_string())),
                Some(Ok(frame)) => {
                    if let Ok(data) = frame.into_data() {
                        return Ok(Some(data));
                    }
                }
            }
        },
    }
}
pub async fn consume_sse<F>(
    mut body: HttpBodyStream,
    idle_timeout: Duration,
    max_line_bytes: usize,
    clock: &dyn Clock,
    cancel: &CancellationToken,
    mut on_event: F,
) -> Result<(), TransportFailure>
where
    F: FnMut(SseEvent),
{
    let mut line = Vec::new();
    let mut event = None;
    let mut data = Vec::new();
    loop {
        let chunk = tokio::select! { biased; () = cancel.cancelled() => return Err(TransportFailure::Cancelled), () = clock.sleep(idle_timeout) => return Err(TransportFailure::IdleTimeout), result = next_chunk(&mut body) => result? };
        let Some(chunk) = chunk else {
            if !line.is_empty() {
                process_line(&line, &mut event, &mut data, &mut on_event);
            }
            flush(&mut event, &mut data, &mut on_event);
            return Ok(());
        };
        let mut rest: &[u8] = &chunk;
        while !rest.is_empty() {
            let newline = rest.iter().position(|&byte| byte == b'\n');
            let segment = &rest[..newline.unwrap_or(rest.len())];
            if line.len() + segment.len() > max_line_bytes {
                return Err(TransportFailure::BodyTooLarge {
                    limit: max_line_bytes as u64,
                });
            }
            line.extend_from_slice(segment);
            let Some(index) = newline else { break };
            if line.last() == Some(&b'\r') {
                line.pop();
            }
            process_line(&line, &mut event, &mut data, &mut on_event);
            line.clear();
            rest = &rest[index + 1..];
        }
    }
}
fn process_line<F: FnMut(SseEvent)>(
    line: &[u8],
    event: &mut Option<String>,
    data: &mut Vec<String>,
    emit: &mut F,
) {
    if line.is_empty() {
        flush(event, data, emit);
        return;
    }
    if line[0] == b':' {
        return;
    }
    let (field, value) = match line.iter().position(|&c| c == b':') {
        Some(i) => (&line[..i], &line[i + 1..]),
        None => (line, &[][..]),
    };
    let value = value.strip_prefix(b" ").unwrap_or(value);
    match field {
        b"data" => data.push(String::from_utf8_lossy(value).into_owned()),
        b"event" => *event = Some(String::from_utf8_lossy(value).into_owned()),
        _ => {}
    }
}
fn flush<F: FnMut(SseEvent)>(event: &mut Option<String>, data: &mut Vec<String>, emit: &mut F) {
    if !data.is_empty() {
        emit(SseEvent {
            event: event.take(),
            data: data.join("\n"),
        });
        data.clear();
    } else {
        *event = None;
    }
}
