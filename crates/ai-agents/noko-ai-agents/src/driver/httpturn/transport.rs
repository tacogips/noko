use super::{DispatchStage, map_httpx_stage};
use crate::executor::BoxFuture;
use bytes::Bytes;
use http::{HeaderMap, Method, Request};
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, HttpxError, RedirectPolicy};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

#[derive(Clone, Debug)]
pub struct HttpRequest {
    pub method: Method,
    pub url: String,
    pub headers: HeaderMap,
    pub body: Bytes,
    pub timeout: Option<Duration>,
}
#[derive(Debug)]
pub struct BufferedHttpResponse {
    pub status: u16,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}
pub enum HttpBodyStream {
    Incoming(hyper::body::Incoming),
    Chunks(tokio::sync::mpsc::Receiver<Result<Bytes, String>>),
}
pub struct StreamingHttpResponse {
    pub status: u16,
    pub headers: HeaderMap,
    pub body: HttpBodyStream,
}
#[derive(Debug, PartialEq, Eq)]
pub enum TransportFailure {
    Cancelled,
    RedirectRefused {
        status: u16,
    },
    Transport {
        stage: DispatchStage,
        bytes_written: bool,
        message: String,
    },
    BodyTooLarge {
        limit: u64,
    },
    IdleTimeout,
    BodyIo(String),
}
pub trait StreamingHttpTransport: Send + Sync {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        max_body_bytes: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>>;
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>>;
}
#[derive(Default)]
pub struct HttpxTransport;
impl HttpxTransport {
    pub fn new() -> Self {
        Self
    }
    async fn dispatch(
        &self,
        req: HttpRequest,
        cancel: &CancellationToken,
    ) -> Result<http::Response<hyper::body::Incoming>, TransportFailure> {
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        let request = Request::builder()
            .method(req.method)
            .uri(&req.url)
            .body(req.body)
            .map_err(|e| TransportFailure::Transport {
                stage: DispatchStage::BeforeSend,
                bytes_written: false,
                message: format!("invalid request: {e}"),
            })?;
        let (mut parts, body) = request.into_parts();
        parts.headers = req.headers;
        let client = HttpxClient::new(ClientOptions {
            timeout: req.timeout,
            redirect: RedirectPolicy::RefuseRedirects,
            ..ClientOptions::default()
        });
        let result = client
            .execute(Request::from_parts(parts, body), cancel)
            .await;
        if cancel.is_cancelled() {
            return Err(TransportFailure::Cancelled);
        }
        let response = result.map_err(map_error)?;
        if response.status().is_redirection() {
            return Err(TransportFailure::RedirectRefused {
                status: response.status().as_u16(),
            });
        }
        Ok(response)
    }
}
fn map_error(error: HttpxError) -> TransportFailure {
    match error {
        HttpxError::Cancelled => TransportFailure::Cancelled,
        HttpxError::Transport { failure, source } => TransportFailure::Transport {
            stage: map_httpx_stage(failure.stage),
            bytes_written: failure.bytes_written,
            message: source.to_string(),
        },
        HttpxError::BodyTooLarge { limit } => TransportFailure::BodyTooLarge { limit },
        other => TransportFailure::BodyIo(other.to_string()),
    }
}
impl StreamingHttpTransport for HttpxTransport {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let response = self.dispatch(req, cancel).await?;
            let status = response.status().as_u16();
            let headers = response.headers().clone();
            let body = tokio::select! { biased; () = cancel.cancelled() => return Err(TransportFailure::Cancelled), result = noko_httpx::read_body(response, limit) => result.map_err(map_error)? };
            Ok(BufferedHttpResponse {
                status,
                headers,
                body,
            })
        })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            let response = self.dispatch(req, cancel).await?;
            let (parts, body) = response.into_parts();
            Ok(StreamingHttpResponse {
                status: parts.status.as_u16(),
                headers: parts.headers,
                body: HttpBodyStream::Incoming(body),
            })
        })
    }
}
