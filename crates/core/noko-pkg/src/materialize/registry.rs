//! Bounded registry archive downloads into caller-owned private staging files.
use bytes::Bytes;
use http::{
    Request, StatusCode,
    header::{CONTENT_LENGTH, CONTENT_RANGE},
};
use http_body_util::BodyExt;
use noko_httpx::{HttpDoer, HttpxError};
use std::{
    fmt::Write as _,
    future::Future,
    io::{self, Write},
    pin::Pin,
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use url::Url;

const PROGRESS_TIMEOUT: Duration = Duration::from_secs(30);
/// A wire-encoding budget allowing twice the expanded payload plus maximum ZIP
/// entry headers, names, extra fields and comments for the accepted inventory.
/// Unusually inefficient encodings and padding beyond this budget are rejected.
pub const MAX_ARCHIVE_BYTES: u64 = 2 * crate::archive::MAX_EXPANDED_BYTES
    + crate::archive::MAX_ENTRIES as u64 * (5 * u16::MAX as u64 + 256)
    + 131_072;

#[derive(Debug, thiserror::Error)]
pub enum DownloadError {
    #[error("archive request failed: {0}")]
    Transport(#[from] HttpxError),
    #[error("invalid archive request: {0}")]
    Request(#[from] http::Error),
    #[error("archive staging failed: {0}")]
    Io(#[from] io::Error),
    #[error("archive request returned HTTP {0}")]
    Status(StatusCode),
    #[error("invalid or oversized archive response")]
    InvalidResponse,
    #[error("archive request cancelled or timed out")]
    Interrupted,
    #[error("archive digest mismatch")]
    DigestMismatch,
}

/// The writer must be a private staging file that the caller discards on error.
/// Success means every byte written matches the trusted expected raw digest.
pub trait ArchiveDownloader: Send + Sync {
    fn download<'a>(
        &'a self,
        url: &'a Url,
        expected_sha256: &'a str,
        output: &'a mut (dyn Write + Send),
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), DownloadError>> + Send + 'a>>;
}

/// Adapter over the existing guarded HTTP transport. The caller supplies a
/// transport configured with the appropriate IP guard and redirect policy.
pub struct HttpArchiveDownloader<'a> {
    http: &'a dyn HttpDoer,
    loopback_origin: Option<Url>,
}
impl<'a> HttpArchiveDownloader<'a> {
    pub fn new(http: &'a dyn HttpDoer) -> Self {
        Self {
            http,
            loopback_origin: None,
        }
    }

    /// Redirect requests to a caller-selected loopback origin for local testing.
    /// Registry-provided URLs are still required to be HTTPS.
    pub fn with_loopback_origin(mut self, origin: Url) -> Result<Self, DownloadError> {
        let loopback = match origin.host() {
            Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
            Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
            _ => false,
        };
        if origin.scheme() != "http"
            || !loopback
            || !origin.username().is_empty()
            || origin.password().is_some()
            || origin.path() != "/"
            || origin.query().is_some()
            || origin.fragment().is_some()
        {
            return Err(DownloadError::InvalidResponse);
        }
        self.loopback_origin = Some(origin);
        Ok(self)
    }
}

impl ArchiveDownloader for HttpArchiveDownloader<'_> {
    fn download<'a>(
        &'a self,
        url: &'a Url,
        expected_sha256: &'a str,
        output: &'a mut (dyn Write + Send),
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), DownloadError>> + Send + 'a>> {
        Box::pin(async move {
            if url.scheme() != "https"
                || url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
                || url.fragment().is_some()
                || !valid_digest(expected_sha256)
            {
                return Err(DownloadError::InvalidResponse);
            }
            let mut endpoint = self.loopback_origin.clone().unwrap_or_else(|| url.clone());
            if self.loopback_origin.is_some() {
                endpoint.set_path(url.path());
                endpoint.set_query(url.query());
            }
            transfer(self.http, &endpoint, expected_sha256, output, cancel).await
        })
    }
}

fn valid_digest(digest: &str) -> bool {
    digest
        .strip_prefix("sha256:")
        .is_some_and(|hex| hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
}

async fn wait_for_progress<T>(
    cancel: &CancellationToken,
    step: impl Future<Output = T>,
) -> Result<T, DownloadError> {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(DownloadError::Interrupted),
        result = tokio::time::timeout(PROGRESS_TIMEOUT, step) => {
            result.map_err(|_| DownloadError::Interrupted)
        }
    }
}

async fn transfer(
    http: &dyn HttpDoer,
    url: &Url,
    expected: &str,
    output: &mut (dyn Write + Send),
    cancel: &CancellationToken,
) -> Result<(), DownloadError> {
    let request = Request::get(url.as_str()).body(Bytes::new())?;
    let response = wait_for_progress(cancel, http.execute(request, cancel)).await??;
    if response.status() != StatusCode::OK {
        return Err(DownloadError::Status(response.status()));
    }
    if response.headers().contains_key(CONTENT_RANGE) {
        return Err(DownloadError::InvalidResponse);
    }
    let mut lengths = response.headers().get_all(CONTENT_LENGTH).iter();
    let declared = lengths
        .next()
        .map(|value| {
            value
                .to_str()
                .ok()
                .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
                .and_then(|s| s.parse::<u64>().ok())
                .filter(|size| *size <= MAX_ARCHIVE_BYTES)
                .ok_or(DownloadError::InvalidResponse)
        })
        .transpose()?;
    if lengths.next().is_some() {
        return Err(DownloadError::InvalidResponse);
    }
    let limit = declared.unwrap_or(MAX_ARCHIVE_BYTES);
    let mut received = 0;
    let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
    let mut body = response.into_body();
    while let Some(frame) = wait_for_progress(cancel, body.frame()).await? {
        let frame = frame.map_err(|error| HttpxError::Body(Box::new(error)))?;
        if let Ok(bytes) = frame.into_data() {
            received = advance(received, bytes.len(), limit)?;
            output.write_all(&bytes)?;
            hash.update(&bytes);
        }
    }
    if declared.is_some_and(|size| received != size) {
        return Err(DownloadError::InvalidResponse);
    }
    let mut actual = String::from("sha256:");
    for byte in hash.finish().as_ref() {
        let _ = write!(actual, "{byte:02x}");
    }
    if !actual.eq_ignore_ascii_case(expected) {
        return Err(DownloadError::DigestMismatch);
    }
    Ok(())
}

fn advance(received: u64, size: usize, limit: u64) -> Result<u64, DownloadError> {
    received
        .checked_add(size as u64)
        .filter(|next| *next <= limit)
        .ok_or(DownloadError::InvalidResponse)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cumulative_response_limit_allows_exact_bound_and_rejects_growth() {
        let received = advance(0, 3, 5).unwrap();
        let received = advance(received, 2, 5).unwrap();
        assert_eq!(received, 5);
        assert!(matches!(
            advance(received, 1, 5),
            Err(DownloadError::InvalidResponse)
        ));
        assert!(matches!(
            advance(u64::MAX, 1, u64::MAX),
            Err(DownloadError::InvalidResponse)
        ));
    }
}
