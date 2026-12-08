use super::{DispatchStage, map_httpx_stage};
use crate::executor::BoxFuture;
use bytes::Bytes;
use http::{HeaderMap, Method, Request};
use noko_httpx::{
    ClientOptions, HttpDoer, HttpxClient, HttpxError, IpGuard, PublicIpGuard, RedirectPolicy,
};
use std::{
    net::IpAddr,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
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
/// Addresses a credential-bearing vendor request may connect to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Destination {
    /// Every resolved address must be publicly routable.
    Public,
    /// Every resolved address must be loopback.
    Loopback,
}
struct LoopbackIpGuard;
impl IpGuard for LoopbackIpGuard {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError> {
        if ip.is_loopback() {
            Ok(())
        } else {
            Err(HttpxError::SsrfBlocked { ip })
        }
    }
}
impl Destination {
    fn guard(self) -> Arc<dyn IpGuard> {
        match self {
            Self::Public => Arc::new(PublicIpGuard),
            Self::Loopback => Arc::new(LoopbackIpGuard),
        }
    }
}
/// Distinct client configurations retained for reuse. Callers choose timeouts
/// from a few fixed values, so the bound only guards against unbounded growth.
const MAX_SHARED_CLIENTS: usize = 32;
type ClientKey = (Option<Destination>, Option<Duration>);
/// The process-wide client for one destination restriction and timeout.
fn shared_client(destination: Option<Destination>, timeout: Option<Duration>) -> Arc<HttpxClient> {
    static CLIENTS: Mutex<Vec<(ClientKey, Arc<HttpxClient>)>> = Mutex::new(Vec::new());
    let key = (destination, timeout);
    let mut clients = CLIENTS.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some((_, client)) = clients.iter().find(|(existing, _)| *existing == key) {
        return Arc::clone(client);
    }
    let client = Arc::new(HttpxClient::new(ClientOptions {
        timeout,
        redirect: RedirectPolicy::RefuseRedirects,
        ip_guard: destination.map(Destination::guard),
        ..ClientOptions::default()
    }));
    if clients.len() < MAX_SHARED_CLIENTS {
        clients.push((key, Arc::clone(&client)));
    }
    client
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
    /// Whether the host that constructed this transport admits loopback vendor
    /// endpoints, including plain HTTP to them. Session configuration cannot
    /// change this answer.
    fn admits_loopback(&self) -> bool {
        false
    }
    /// Buffered send restricted at connect time to `destination`.
    ///
    /// Every transport that opens sockets must override this; the default is
    /// only suitable for in-memory transports.
    fn send_buffered_to<'a>(
        &'a self,
        req: HttpRequest,
        _destination: Destination,
        max_body_bytes: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        self.send_buffered(req, max_body_bytes, cancel)
    }
    /// Streaming counterpart of [`Self::send_buffered_to`].
    fn send_streaming_to<'a>(
        &'a self,
        req: HttpRequest,
        _destination: Destination,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        self.send_streaming(req, cancel)
    }
}
/// Routes the ordinary send methods through the destination-restricted ones so
/// shared retry helpers keep the restriction on every attempt.
pub(crate) struct DestinationTransport<'t> {
    pub(crate) inner: &'t dyn StreamingHttpTransport,
    pub(crate) destination: Destination,
}
impl StreamingHttpTransport for DestinationTransport<'_> {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        max_body_bytes: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        self.inner
            .send_buffered_to(req, self.destination, max_body_bytes, cancel)
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        self.inner.send_streaming_to(req, self.destination, cancel)
    }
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
        destination: Option<Destination>,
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
        let client = shared_client(destination, req.timeout);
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
        HttpxError::SsrfBlocked { .. } => TransportFailure::Transport {
            stage: DispatchStage::BeforeSend,
            bytes_written: false,
            message: "destination address is not admitted".into(),
        },
        HttpxError::BodyTooLarge { limit } => TransportFailure::BodyTooLarge { limit },
        other => TransportFailure::BodyIo(other.to_string()),
    }
}
impl HttpxTransport {
    async fn buffered(
        &self,
        req: HttpRequest,
        destination: Option<Destination>,
        limit: u64,
        cancel: &CancellationToken,
    ) -> Result<BufferedHttpResponse, TransportFailure> {
        let response = self.dispatch(req, destination, cancel).await?;
        let status = response.status().as_u16();
        let headers = response.headers().clone();
        let body = tokio::select! { biased; () = cancel.cancelled() => return Err(TransportFailure::Cancelled), result = noko_httpx::read_body(response, limit) => result.map_err(map_error)? };
        Ok(BufferedHttpResponse {
            status,
            headers,
            body,
        })
    }
    async fn streaming(
        &self,
        req: HttpRequest,
        destination: Option<Destination>,
        cancel: &CancellationToken,
    ) -> Result<StreamingHttpResponse, TransportFailure> {
        let response = self.dispatch(req, destination, cancel).await?;
        let (parts, body) = response.into_parts();
        Ok(StreamingHttpResponse {
            status: parts.status.as_u16(),
            headers: parts.headers,
            body: HttpBodyStream::Incoming(body),
        })
    }
}
impl StreamingHttpTransport for HttpxTransport {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(self.buffered(req, None, limit, cancel))
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(self.streaming(req, None, cancel))
    }
    fn send_buffered_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(self.buffered(req, Some(destination), limit, cancel))
    }
    fn send_streaming_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(self.streaming(req, Some(destination), cancel))
    }
}

/// [`HttpxTransport`] for a host that deliberately serves vendor APIs from
/// loopback (local development and fixtures). Constructing it is the only
/// opt-in; it never admits non-loopback private addresses or remote plain HTTP.
#[derive(Default)]
pub struct LoopbackHttpxTransport;
impl StreamingHttpTransport for LoopbackHttpxTransport {
    fn send_buffered<'a>(
        &'a self,
        req: HttpRequest,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move { HttpxTransport.buffered(req, None, limit, cancel).await })
    }
    fn send_streaming<'a>(
        &'a self,
        req: HttpRequest,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move { HttpxTransport.streaming(req, None, cancel).await })
    }
    fn admits_loopback(&self) -> bool {
        true
    }
    fn send_buffered_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        limit: u64,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>> {
        Box::pin(async move {
            HttpxTransport
                .buffered(req, Some(destination), limit, cancel)
                .await
        })
    }
    fn send_streaming_to<'a>(
        &'a self,
        req: HttpRequest,
        destination: Destination,
        cancel: &'a CancellationToken,
    ) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>> {
        Box::pin(async move {
            HttpxTransport
                .streaming(req, Some(destination), cancel)
                .await
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clients_are_shared_per_destination_and_timeout() {
        let public = shared_client(Some(Destination::Public), None);
        assert!(Arc::ptr_eq(
            &public,
            &shared_client(Some(Destination::Public), None)
        ));
        for (destination, timeout) in [
            (Some(Destination::Loopback), None),
            (None, None),
            (Some(Destination::Public), Some(Duration::from_secs(7))),
        ] {
            assert!(!Arc::ptr_eq(&public, &shared_client(destination, timeout)));
        }
    }
}
