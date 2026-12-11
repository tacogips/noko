#![forbid(unsafe_code)]

use bytes::Bytes;
use http::{Request, Response, StatusCode};
use http_body_util::{BodyExt, Full};
use hyper::{body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::{TokioIo, TokioTimer};
use noko_plugin_s3_app::Application;
use rustls_pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use std::{convert::Infallible, net::SocketAddr, sync::Arc, time::Duration};
use tokio::{net::TcpListener, sync::Semaphore, task::JoinSet};
use tokio_util::sync::CancellationToken;

#[derive(Debug, thiserror::Error)]
pub enum ServerError {
    #[error("listener error")]
    Listener(#[from] std::io::Error),
    #[error("invalid TLS configuration")]
    Tls,
    #[error("backend close failed")]
    Backend(#[from] noko_plugin_s3_core::BackendError),
    #[error("plain HTTP requires a loopback address")]
    NonLoopback,
}

/// Bounds on what unauthenticated peers can hold open.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConnectionLimits {
    /// Connections served at once. Further peers wait in the listen backlog.
    pub max_connections: usize,
    /// Time allowed to complete the TLS handshake.
    pub handshake_timeout: Duration,
    /// Time allowed to receive a request head, including on an idle
    /// keep-alive connection.
    pub header_read_timeout: Duration,
}
impl ConnectionLimits {
    /// Defaults scaled from the request concurrency: four connections per
    /// request slot, at least 64, and never fewer than the request slots.
    pub fn for_concurrency(max_concurrent_requests: usize) -> Self {
        Self {
            max_connections: max_concurrent_requests
                .saturating_mul(4)
                .clamp(64, 4096)
                .max(max_concurrent_requests)
                .min(Semaphore::MAX_PERMITS),
            handshake_timeout: Duration::from_secs(10),
            header_read_timeout: Duration::from_secs(30),
        }
    }
}

pub struct S3Server {
    limits: ConnectionLimits,
    listener: TcpListener,
    app: Arc<Application>,
    tls: Option<tokio_rustls::TlsAcceptor>,
    requests: Arc<Semaphore>,
    bytes: Arc<Semaphore>,
}
impl S3Server {
    pub async fn bind(app: Arc<Application>) -> Result<Self, ServerError> {
        let config = app.config();
        let tls = if config.listener.development_plaintext {
            if !config.listener.bind_addr.ip().is_loopback() {
                return Err(ServerError::NonLoopback);
            }
            None
        } else {
            let cert_path = config
                .listener
                .tls_cert_path
                .as_ref()
                .ok_or(ServerError::Tls)?;
            let key_path = config
                .listener
                .tls_key_path
                .as_ref()
                .ok_or(ServerError::Tls)?;
            let certs = CertificateDer::pem_file_iter(cert_path)
                .map_err(|_| ServerError::Tls)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| ServerError::Tls)?;
            let key = PrivateKeyDer::from_pem_file(key_path).map_err(|_| ServerError::Tls)?;
            let tls = rustls::ServerConfig::builder()
                .with_no_client_auth()
                .with_single_cert(certs, key)
                .map_err(|_| ServerError::Tls)?;
            Some(tokio_rustls::TlsAcceptor::from(Arc::new(tls)))
        };
        let listener = TcpListener::bind(config.listener.bind_addr).await?;
        if config.limits.max_concurrent_requests > Semaphore::MAX_PERMITS {
            return Err(ServerError::Tls);
        }
        let requests = Arc::new(Semaphore::new(config.limits.max_concurrent_requests));
        let byte_count =
            usize::try_from(config.limits.max_in_flight_bytes).map_err(|_| ServerError::Tls)?;
        if byte_count > Semaphore::MAX_PERMITS {
            return Err(ServerError::Tls);
        }
        let bytes = Arc::new(Semaphore::new(byte_count));
        Ok(Self {
            limits: ConnectionLimits::for_concurrency(config.limits.max_concurrent_requests),
            listener,
            app,
            tls,
            requests,
            bytes,
        })
    }
    /// Replace the default connection limits. At least one connection is served.
    #[must_use]
    pub fn with_connection_limits(mut self, limits: ConnectionLimits) -> Self {
        self.limits = ConnectionLimits {
            max_connections: limits.max_connections.clamp(1, Semaphore::MAX_PERMITS),
            ..limits
        };
        self
    }
    pub fn local_addr(&self) -> Result<SocketAddr, ServerError> {
        Ok(self.listener.local_addr()?)
    }
    pub async fn serve(self, cancel: CancellationToken) -> Result<(), ServerError> {
        let Self {
            limits,
            listener,
            app,
            tls,
            requests,
            bytes,
        } = self;
        let mut tasks = JoinSet::new();
        let connections = Arc::new(Semaphore::new(limits.max_connections));
        let result = loop {
            tokio::select! { biased;
                () = cancel.cancelled() => break Ok(()),
                // A connection slot is held before accepting, so excess peers
                // create no task. The semaphore is never closed.
                (permit, accepted) = async {
                    let permit = connections.clone().acquire_owned().await;
                    (permit, listener.accept().await)
                } => match accepted {
                    Ok((stream, _)) => {
                        let app = app.clone(); let tls = tls.clone(); let requests = requests.clone(); let bytes = bytes.clone(); let cancel = cancel.clone();
                        tasks.spawn(async move {
                            let _permit = permit;
                            let header_read_timeout = limits.header_read_timeout;
                            let Some(tls) = tls else {
                                connection(stream, app, requests, bytes, cancel, header_read_timeout).await;
                                return;
                            };
                            let accepted = tokio::select! {
                                () = cancel.cancelled() => return,
                                accepted = tokio::time::timeout(limits.handshake_timeout, tls.accept(stream)) => accepted,
                            };
                            if let Ok(Ok(stream)) = accepted {
                                connection(stream, app, requests, bytes, cancel, header_read_timeout).await;
                            }
                        });
                    },
                    Err(err) => break Err(ServerError::Listener(err)),
                },
                Some(_) = tasks.join_next(), if !tasks.is_empty() => {},
            }
        };
        drop(listener);
        while tasks.join_next().await.is_some() {}
        app.close().await?;
        result
    }
}
async fn connection<S>(
    stream: S,
    app: Arc<Application>,
    requests: Arc<Semaphore>,
    bytes: Arc<Semaphore>,
    cancel: CancellationToken,
    header_read_timeout: Duration,
) where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let max_headers = app.config().limits.max_header_bytes;
    let count = (max_headers / 2).clamp(1, 1024);
    let service = service_fn(move |req| handle(req, app.clone(), requests.clone(), bytes.clone()));
    let mut builder = http1::Builder::new();
    builder
        .timer(TokioTimer::new())
        .header_read_timeout(header_read_timeout)
        .max_headers(count)
        .max_buf_size(max_headers.max(8192));
    let conn = builder.serve_connection(TokioIo::new(stream), service);
    tokio::pin!(conn);
    tokio::select! { _ = &mut conn => {}, () = cancel.cancelled() => { conn.as_mut().graceful_shutdown(); let _ = conn.await; } }
}
async fn handle(
    req: Request<Incoming>,
    app: Arc<Application>,
    requests: Arc<Semaphore>,
    bytes: Arc<Semaphore>,
) -> Result<Response<BoundedBody>, Infallible> {
    let Ok(_request_permit) = requests.try_acquire_owned() else {
        return Ok(empty(StatusCode::SERVICE_UNAVAILABLE));
    };
    let limits = &app.config().limits;
    let header_bytes: usize = req
        .headers()
        .iter()
        .map(|(name, value)| name.as_str().len() + value.as_bytes().len() + 4)
        .sum();
    if header_bytes > limits.max_header_bytes
        || req.headers().len() > (limits.max_header_bytes / 2).clamp(1, 1024)
    {
        return Ok(empty(StatusCode::REQUEST_HEADER_FIELDS_TOO_LARGE));
    }
    if let Some(length) = req
        .headers()
        .get("content-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok())
        && length > limits.max_object_bytes
    {
        return Ok(empty(StatusCode::PAYLOAD_TOO_LARGE));
    }
    let (parts, mut body) = req.into_parts();
    let mut data = Vec::new();
    let mut permits = Vec::new();
    while let Some(frame) = body.frame().await {
        let Ok(frame) = frame else {
            return Ok(empty(StatusCode::BAD_REQUEST));
        };
        if let Ok(chunk) = frame.into_data() {
            if chunk.len() > limits.max_chunk_bytes
                || data.len().saturating_add(chunk.len()) as u64 > limits.max_object_bytes
            {
                return Ok(empty(StatusCode::PAYLOAD_TOO_LARGE));
            }
            let Ok(amount) = u32::try_from(chunk.len()) else {
                return Ok(empty(StatusCode::PAYLOAD_TOO_LARGE));
            };
            let Ok(permit) = bytes.clone().try_acquire_many_owned(amount) else {
                return Ok(empty(StatusCode::SERVICE_UNAVAILABLE));
            };
            permits.push(permit);
            data.extend_from_slice(&chunk);
        }
    }
    let response = app.handle(Request::from_parts(parts, data)).await;
    let (parts, body) = response.into_parts();
    drop(permits);
    let Ok(amount) = u32::try_from(body.len()) else {
        return Ok(empty(StatusCode::SERVICE_UNAVAILABLE));
    };
    let Ok(permit) = bytes.try_acquire_many_owned(amount) else {
        return Ok(empty(StatusCode::SERVICE_UNAVAILABLE));
    };
    Ok(Response::from_parts(
        parts,
        BoundedBody {
            inner: Full::new(Bytes::from(body)),
            _permit: Some(permit),
        },
    ))
}
struct BoundedBody {
    inner: Full<Bytes>,
    _permit: Option<tokio::sync::OwnedSemaphorePermit>,
}
impl hyper::body::Body for BoundedBody {
    type Data = Bytes;
    type Error = Infallible;
    fn poll_frame(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Result<hyper::body::Frame<Bytes>, Infallible>>> {
        std::pin::Pin::new(&mut self.inner).poll_frame(cx)
    }
    fn is_end_stream(&self) -> bool {
        self.inner.is_end_stream()
    }
    fn size_hint(&self) -> hyper::body::SizeHint {
        self.inner.size_hint()
    }
}
fn empty(status: StatusCode) -> Response<BoundedBody> {
    let mut response = Response::new(BoundedBody {
        inner: Full::new(Bytes::new()),
        _permit: None,
    });
    *response.status_mut() = status;
    response
}
