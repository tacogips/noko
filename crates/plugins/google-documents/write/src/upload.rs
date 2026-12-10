//! Drive resumable upload state machine. The caller supplies a redirect-refusing transport.

use std::{future::Future, pin::Pin, time::Duration};

use bytes::Bytes;
use http::{
    HeaderValue, Request,
    header::{AUTHORIZATION, CONTENT_RANGE, LOCATION, RANGE},
};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy};
use tokio_util::sync::CancellationToken;
pub use url::Url;

pub const CHUNK_SIZE: usize = 256 * 1024;
pub const MAX_UPLOAD_SIZE: usize = 64 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UploadError {
    ProviderError,
    OutcomeUnknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadResponse {
    pub status: u16,
    pub range: Option<String>,
    pub location: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TransportError;

/// Transport implementations must refuse redirects and report dispatch failures as errors.
pub trait UploadTransport {
    fn send_chunk<'a>(
        &'a mut self,
        session: &'a Url,
        offset: usize,
        total: usize,
        bytes: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>>;
}

/// Concrete transport with redirects disabled and a finite deadline.
pub struct HttpUploadTransport {
    client: HttpxClient,
    cancel: CancellationToken,
    authorization: HeaderValue,
}

impl HttpUploadTransport {
    #[must_use]
    pub fn new(cancel: CancellationToken, authorization: HeaderValue) -> Self {
        let options = ClientOptions {
            timeout: Some(Duration::from_secs(30)),
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        };
        Self {
            client: HttpxClient::new(options),
            cancel,
            authorization,
        }
    }
}

impl UploadTransport for HttpUploadTransport {
    fn send_chunk<'a>(
        &'a mut self,
        session: &'a Url,
        offset: usize,
        total: usize,
        bytes: &'a [u8],
    ) -> Pin<Box<dyn Future<Output = Result<UploadResponse, TransportError>> + Send + 'a>> {
        Box::pin(async move {
            let end = offset
                .checked_add(bytes.len())
                .and_then(|n| n.checked_sub(1))
                .ok_or(TransportError)?;
            let request = Request::builder()
                .method("PUT")
                .uri(session.as_str())
                .header(CONTENT_RANGE, format!("bytes {offset}-{end}/{total}"))
                .header(AUTHORIZATION, self.authorization.clone())
                .body(Bytes::copy_from_slice(bytes))
                .map_err(|_| TransportError)?;
            let response = self
                .client
                .execute(request, &self.cancel)
                .await
                .map_err(|_| TransportError)?;
            let status = response.status().as_u16();
            let header = |name| {
                let values = response.headers().get_all(name);
                let mut entries = values.iter();
                let first = entries.next();
                if status == 308 && entries.next().is_some() {
                    return Err(TransportError);
                }
                Ok(first.map(|v| v.to_str().unwrap_or("invalid header").to_owned()))
            };
            Ok(UploadResponse {
                status,
                range: header(RANGE)?,
                location: header(LOCATION)?,
            })
        })
    }
}

pub(crate) fn validate_session(value: &str) -> Result<Url, UploadError> {
    let url = Url::parse(value).map_err(|_| UploadError::ProviderError)?;
    if url.scheme() != "https"
        || !matches!(
            url.host_str(),
            Some("www.googleapis.com" | "upload.googleapis.com")
        )
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        return Err(UploadError::ProviderError);
    }
    // URL normalizes an explicit default port, so inspect the original authority too.
    let authority = value
        .strip_prefix("https://")
        .and_then(|v| v.split('/').next());
    if authority.is_none_or(|v| v.contains(':') || v.contains('@')) {
        return Err(UploadError::ProviderError);
    }
    Ok(url)
}

pub(crate) fn next_offset(
    range: Option<&str>,
    offset: usize,
    total: usize,
) -> Result<usize, UploadError> {
    let Some(range) = range else {
        return if offset == 0 {
            Ok(0)
        } else {
            Err(UploadError::ProviderError)
        };
    };
    let digits = range
        .strip_prefix("bytes=0-")
        .ok_or(UploadError::ProviderError)?;
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err(UploadError::ProviderError);
    }
    let last = digits
        .parse::<usize>()
        .map_err(|_| UploadError::ProviderError)?;
    if last >= total.saturating_sub(1) {
        return Err(UploadError::ProviderError);
    }
    Ok(last + 1)
}

/// Uploads a bounded payload, never retrying uncertain writes.
pub async fn resumable_upload<T: UploadTransport>(
    transport: &mut T,
    session: &str,
    payload: &[u8],
) -> Result<(), UploadError> {
    if payload.is_empty() || payload.len() > MAX_UPLOAD_SIZE {
        return Err(UploadError::ProviderError);
    }
    let mut session = validate_session(session)?;
    let total = payload.len();
    let mut offset = 0;
    let mut stalled = 0;
    loop {
        let end = (offset + CHUNK_SIZE).min(total);
        let response = transport
            .send_chunk(&session, offset, total, &payload[offset..end])
            .await
            .map_err(|_| UploadError::OutcomeUnknown)?;
        match response.status {
            200..=299 => {
                return if end == total {
                    Ok(())
                } else {
                    Err(UploadError::OutcomeUnknown)
                };
            }
            308 => {
                if let Some(location) = response.location {
                    session = validate_session(&location)?;
                }
                let next = next_offset(response.range.as_deref(), offset, total)?;
                if next < offset || next > end || next >= total {
                    return Err(UploadError::ProviderError);
                }
                if next == offset {
                    if stalled >= 3 {
                        return Err(UploadError::ProviderError);
                    }
                    stalled += 1;
                } else {
                    offset = next;
                    stalled = 0;
                }
            }
            400..=499 => return Err(UploadError::ProviderError),
            _ => return Err(UploadError::OutcomeUnknown),
        }
    }
}
