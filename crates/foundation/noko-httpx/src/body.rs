//! Bounded response-body readers.
use crate::HttpxError;
use bytes::Buf;
use http::Response;
use http_body_util::BodyExt;
use hyper::body::Body;
pub async fn read_body<B>(resp: Response<B>, limit: u64) -> Result<Vec<u8>, HttpxError>
where
    B: Body + Unpin,
    B::Error: std::error::Error + Send + Sync + 'static,
{
    let mut body = resp.into_body();
    let mut out = Vec::new();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|e| HttpxError::Body(Box::new(e)))?;
        if let Ok(mut data) = frame.into_data() {
            if data.remaining() as u64 > limit.saturating_sub(out.len() as u64) {
                return Err(HttpxError::BodyTooLarge { limit });
            }
            while data.has_remaining() {
                let chunk = data.chunk();
                out.extend_from_slice(chunk);
                let n = chunk.len();
                data.advance(n);
            }
        }
    }
    Ok(out)
}
pub async fn read_body_prefix<B>(
    resp: Response<B>,
    limit: u64,
) -> Result<(Vec<u8>, bool), HttpxError>
where
    B: Body + Unpin,
    B::Error: std::error::Error + Send + Sync + 'static,
{
    let mut body = resp.into_body();
    let mut out = Vec::new();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|e| HttpxError::Body(Box::new(e)))?;
        if let Ok(mut data) = frame.into_data() {
            while data.has_remaining() {
                let chunk = data.chunk();
                let n = chunk.len();
                let available = limit.saturating_sub(out.len() as u64).min(n as u64) as usize;
                out.extend_from_slice(&chunk[..available]);
                if available < n {
                    return Ok((out, true));
                }
                data.advance(n);
            }
        }
    }
    Ok((out, false))
}
