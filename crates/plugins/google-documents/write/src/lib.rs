#![forbid(unsafe_code)]
//! Google Docs, Sheets and Drive write requests.

#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks;

mod operations;
pub mod upload;
pub use operations::WriteOperation;

use bytes::Bytes;
use http::{Request, StatusCode, header};
use noko_httpx::{HttpDoer, read_body};
use serde_json::Value;
use std::{future::Future, pin::Pin};
use thiserror::Error;
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

/// Largest supported serialized request body.
pub const MAX_REQUEST_BYTES: usize = 8 * 1024 * 1024;

/// Failures do not expose request, response, or credential contents.
#[derive(Debug, Error)]
pub enum WriteError {
    #[error("invalid write request")]
    InvalidRequest,
    #[error("write operation is unsupported")]
    UnsupportedOperation,
    #[error("write request exceeds its size limit")]
    InputTooLarge,
    #[error("write outcome is unknown")]
    OutcomeUnknown,
    #[error("write request failed before dispatch")]
    Transport,
    #[error("provider returned HTTP {0}")]
    Provider(StatusCode),
    #[error("response exceeded its byte limit or could not be read; write outcome is unknown")]
    ResponseBody,
}

/// Construct a fixed-host authenticated request. Credentials are marked sensitive.
pub fn authenticated_request(
    operation: WriteOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    body: Option<&Value>,
    bearer: &str,
) -> Result<Request<Bytes>, WriteError> {
    if bearer.is_empty() {
        return Err(WriteError::InvalidRequest);
    }
    let (method, url, body) = operation.request(ids, query, body)?;
    let bearer = Zeroizing::new(format!("Bearer {bearer}"));
    let mut authorization =
        header::HeaderValue::from_str(&bearer).map_err(|_| WriteError::InvalidRequest)?;
    authorization.set_sensitive(true);
    Request::builder()
        .method(method)
        .uri(url.as_str())
        .header(header::AUTHORIZATION, authorization)
        .header(header::CONTENT_TYPE, "application/json")
        .body(body)
        .map_err(|_| WriteError::InvalidRequest)
}

/// Execute a single mutation with no retries and bounded response consumption.
pub async fn execute_write(
    operation: WriteOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    body: Option<&Value>,
    bearer: &str,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, WriteError> {
    if matches!(
        operation,
        WriteOperation::FilesUpload | WriteOperation::FilesReplaceContent
    ) {
        return Err(WriteError::InvalidRequest);
    }
    let request = authenticated_request(operation, ids, query, body, bearer)?;
    execute_request(request, max_bytes, cancel).await
}

/// Initiate and complete a bounded Drive resumable media upload.
pub async fn execute_upload(
    operation: WriteOperation,
    ids: &[&str],
    query: &[(&str, &str)],
    metadata: &Value,
    payload: &[u8],
    bearer: &str,
    cancel: &CancellationToken,
) -> Result<(), WriteError> {
    let authorization = Zeroizing::new(format!("Bearer {bearer}"));
    let mut authorization =
        header::HeaderValue::from_str(&authorization).map_err(|_| WriteError::InvalidRequest)?;
    authorization.set_sensitive(true);
    let mut transport = upload::HttpUploadTransport::new(cancel.clone(), authorization);
    let client = HttpUploadInitiator(noko_plugin_gdocs_core::transport(Default::default()));
    execute_upload_with(
        UploadRequest {
            operation,
            ids,
            query,
            metadata,
            payload,
            bearer,
        },
        &client,
        &mut transport,
        cancel,
    )
    .await
}

/// Inputs for a bounded resumable upload.
pub struct UploadRequest<'a> {
    pub operation: WriteOperation,
    pub ids: &'a [&'a str],
    pub query: &'a [(&'a str, &'a str)],
    pub metadata: &'a Value,
    pub payload: &'a [u8],
    pub bearer: &'a str,
}

/// Execute an upload using supplied transports. The initiation URL remains fixed,
/// and the resumable session is validated before any chunk is sent.
pub async fn execute_upload_with<T: UploadInitiationTransport, U: upload::UploadTransport>(
    input: UploadRequest<'_>,
    client: &T,
    transport: &mut U,
    cancel: &CancellationToken,
) -> Result<(), WriteError> {
    let UploadRequest {
        operation,
        ids,
        query,
        metadata,
        payload,
        bearer,
    } = input;
    if !matches!(
        operation,
        WriteOperation::FilesUpload | WriteOperation::FilesReplaceContent
    ) || payload.is_empty()
        || payload.len() > upload::MAX_UPLOAD_SIZE
    {
        return Err(WriteError::InvalidRequest);
    }
    let mut request = authenticated_request(operation, ids, query, Some(metadata), bearer)?;
    request.headers_mut().insert(
        "x-upload-content-length",
        header::HeaderValue::from_str(&payload.len().to_string())
            .map_err(|_| WriteError::InvalidRequest)?,
    );
    request.headers_mut().insert(
        "x-upload-content-type",
        header::HeaderValue::from_static("application/octet-stream"),
    );
    let response = client.initiate(request, cancel).await?;
    let status = response.status;
    if !status.is_success() {
        return if status.is_server_error() || status.is_redirection() {
            Err(WriteError::OutcomeUnknown)
        } else {
            Err(WriteError::Provider(status))
        };
    }
    let location = response.location.ok_or(WriteError::OutcomeUnknown)?;
    upload::resumable_upload(transport, &location, payload)
        .await
        .map_err(|error| match error {
            upload::UploadError::ProviderError => WriteError::Provider(StatusCode::BAD_REQUEST),
            upload::UploadError::OutcomeUnknown => WriteError::OutcomeUnknown,
        })
}

/// Minimal response to a resumable upload initiation.
pub struct UploadInitiationResponse {
    pub status: StatusCode,
    pub location: Option<String>,
}

/// Initiation transport for testing and embedding; it must refuse redirects.
pub trait UploadInitiationTransport {
    fn initiate<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<UploadInitiationResponse, WriteError>> + Send + 'a>>;
}

struct HttpUploadInitiator(noko_httpx::HttpxClient);
impl UploadInitiationTransport for HttpUploadInitiator {
    fn initiate<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<UploadInitiationResponse, WriteError>> + Send + 'a>>
    {
        Box::pin(async move {
            let response = self
                .0
                .execute(request, cancel)
                .await
                .map_err(|error| match error {
                    noko_httpx::HttpxError::Transport { failure, .. }
                        if failure.not_dispatched() =>
                    {
                        WriteError::Transport
                    }
                    _ => WriteError::OutcomeUnknown,
                })?;
            let mut locations = response.headers().get_all(header::LOCATION).iter();
            let location = locations
                .next()
                .map(|v| {
                    v.to_str()
                        .map(str::to_owned)
                        .map_err(|_| WriteError::OutcomeUnknown)
                })
                .transpose()?;
            if locations.next().is_some() {
                return Err(WriteError::OutcomeUnknown);
            }
            Ok(UploadInitiationResponse {
                status: response.status(),
                location,
            })
        })
    }
}

/// Execute a prepared mutation once, refusing redirects.
pub async fn execute_request(
    request: Request<Bytes>,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, WriteError> {
    if max_bytes == 0 || max_bytes > 64 * 1024 * 1024 {
        return Err(WriteError::InvalidRequest);
    }
    let client = noko_plugin_gdocs_core::transport(Default::default());
    execute_request_with(&client, request, max_bytes, cancel).await
}

/// Execute a prepared mutation with a caller-supplied transport.
pub async fn execute_request_with(
    client: &dyn HttpDoer,
    request: Request<Bytes>,
    max_bytes: u64,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, WriteError> {
    if max_bytes == 0 || max_bytes > 64 * 1024 * 1024 {
        return Err(WriteError::InvalidRequest);
    }
    let response = client
        .execute(request, cancel)
        .await
        .map_err(|error| match error {
            noko_httpx::HttpxError::Transport { failure, .. } if failure.not_dispatched() => {
                WriteError::Transport
            }
            _ => WriteError::OutcomeUnknown,
        })?;
    let status = response.status();
    if !status.is_success() {
        return if status.is_server_error() || status.is_redirection() {
            Err(WriteError::OutcomeUnknown)
        } else {
            Err(WriteError::Provider(status))
        };
    }
    read_body(response, max_bytes)
        .await
        .map_err(|_| WriteError::ResponseBody)
}
