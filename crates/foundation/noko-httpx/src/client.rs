//! Ephemeral direct HTTP transport with connect-time address validation.
use crate::{
    DispatchTracker, ErrInfo, Event, HttpxError, IpGuard, RedirectDecision, RedirectPolicy,
    RedirectRequest, evaluate_redirect,
};
use bytes::Bytes;
use http::{
    Request, Response,
    header::{HOST, LOCATION},
};
use http_body_util::Full;
use hyper::body::Incoming;
use hyper_util::rt::TokioIo;
use std::{
    future::Future,
    net::SocketAddr,
    pin::Pin,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::{net::TcpStream, time::timeout};
use tokio_rustls::TlsConnector;
use tokio_util::sync::CancellationToken;
use url::Url;
#[derive(Clone, Default)]
pub struct ClientOptions {
    pub timeout: Option<Duration>,
    pub header_timeout: Option<Duration>,
    pub redirect: RedirectPolicy,
    pub ip_guard: Option<Arc<dyn IpGuard>>,
    pub tls_config: Option<Arc<rustls::ClientConfig>>,
}
#[derive(Clone, Default)]
pub struct HttpxClient {
    pub(crate) options: ClientOptions,
}
pub trait HttpDoer: Send + Sync {
    fn execute<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<Response<Incoming>, HttpxError>> + Send + 'a>>;
}
fn transport_error(
    tracker: &DispatchTracker,
    error: impl std::error::Error + Send + Sync + 'static,
    info: ErrInfo,
) -> HttpxError {
    HttpxError::Transport {
        failure: tracker.classify(None, Some(info)),
        source: Box::new(error),
    }
}
fn invalid(message: &'static str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidInput, message)
}
/// The Web PKI client configuration, built once per process and shared by every
/// client that does not supply its own `tls_config`.
fn default_tls_config() -> Arc<rustls::ClientConfig> {
    static DEFAULT: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    DEFAULT
        .get_or_init(|| {
            let roots =
                rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            Arc::new(
                rustls::ClientConfig::builder()
                    .with_root_certificates(roots)
                    .with_no_client_auth(),
            )
        })
        .clone()
}
/// Check every resolved address against the guard. One rejected address rejects
/// the whole resolution, whatever its position in the list.
fn validate_addresses(
    guard: Option<&dyn IpGuard>,
    url: &Url,
    addrs: &[SocketAddr],
) -> Result<(), HttpxError> {
    if let Some(guard) = guard {
        for addr in addrs {
            guard.validate_endpoint_ip(url, addr.ip(), addr.port())?;
        }
    }
    Ok(())
}
/// The only path that opens a connection: nothing is dialed until all addresses
/// have passed validation. The inner result reports the dialing outcome.
async fn dial_validated<S, F, Fut>(
    guard: Option<&dyn IpGuard>,
    url: &Url,
    addrs: &[SocketAddr],
    mut dial: F,
) -> Result<std::io::Result<S>, HttpxError>
where
    F: FnMut(SocketAddr) -> Fut,
    Fut: Future<Output = std::io::Result<S>>,
{
    validate_addresses(guard, url, addrs)?;
    let mut last = None;
    for &addr in addrs {
        match dial(addr).await {
            Ok(stream) => return Ok(Ok(stream)),
            Err(error) => last = Some(error),
        }
    }
    Ok(Err(last.unwrap_or_else(|| invalid("no resolved addresses"))))
}
// URL parsing removes an explicitly empty userinfo component. Check the raw
// authority before resolving a Location so that even `https://@host` fails closed.
fn location_has_userinfo(location: &str) -> bool {
    let authority = location
        .strip_prefix("//")
        .or_else(|| location.split_once("://").map(|(_, rest)| rest));
    authority.is_some_and(|value| {
        value
            .split(['/', '?', '#'])
            .next()
            .is_some_and(|authority| authority.contains('@'))
    })
}
impl HttpxClient {
    pub fn new(options: ClientOptions) -> Self {
        Self { options }
    }
    fn tls_config(&self) -> Arc<rustls::ClientConfig> {
        self.options
            .tls_config
            .clone()
            .unwrap_or_else(default_tls_config)
    }
    async fn perform(
        &self,
        request: Request<Bytes>,
        cancel: &CancellationToken,
        tracker: &mut DispatchTracker,
    ) -> Result<Response<Incoming>, HttpxError> {
        let (parts, body) = request.into_parts();
        let mut url = Url::parse(&parts.uri.to_string())
            .map_err(|e| transport_error(&DispatchTracker::default(), e, ErrInfo::default()))?;
        let mut headers = parts.headers;
        let mut method = parts.method;
        let mut data = body;
        let mut hop = 0;
        loop {
            tracker.https = url.scheme() == "https";
            tracker.step(Event::AttemptStart);
            let response = self
                .send_one(&url, &method, &headers, data.clone(), tracker, cancel)
                .await?;
            if !matches!(
                response.status(),
                http::StatusCode::MOVED_PERMANENTLY
                    | http::StatusCode::FOUND
                    | http::StatusCode::SEE_OTHER
                    | http::StatusCode::TEMPORARY_REDIRECT
                    | http::StatusCode::PERMANENT_REDIRECT
            ) || matches!(self.options.redirect, RedirectPolicy::RefuseRedirects)
            {
                return Ok(response);
            }
            let Some(location) = response.headers().get(LOCATION) else {
                return Ok(response);
            };
            let location = location
                .to_str()
                .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
            if location_has_userinfo(location) {
                return Err(HttpxError::RedirectRefused {
                    reason: crate::RedirectRefusalReason::UserInfo,
                });
            }
            let target = url
                .join(location)
                .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
            match evaluate_redirect(
                &self.options.redirect,
                &RedirectRequest {
                    origin: &url,
                    target: &target,
                    status: response.status(),
                    carries_body: !data.is_empty(),
                    hop_count: hop,
                    headers: &headers,
                },
            ) {
                RedirectDecision::Refuse(reason) => {
                    return Err(HttpxError::RedirectRefused { reason });
                }
                RedirectDecision::Follow(new_headers) => headers = new_headers,
            }
            if matches!(
                response.status(),
                http::StatusCode::SEE_OTHER
                    | http::StatusCode::FOUND
                    | http::StatusCode::MOVED_PERMANENTLY
            ) {
                if method != http::Method::GET && method != http::Method::HEAD {
                    method = http::Method::GET;
                }
                data = Bytes::new();
                headers.remove(http::header::CONTENT_LENGTH);
                headers.remove(http::header::CONTENT_TYPE);
                headers.remove(http::header::CONTENT_ENCODING);
                headers.remove(http::header::TRANSFER_ENCODING);
            }
            headers.remove(HOST);
            url = target;
            hop += 1;
        }
    }
    async fn send_one(
        &self,
        url: &Url,
        method: &http::Method,
        headers: &http::HeaderMap,
        data: Bytes,
        tracker: &mut DispatchTracker,
        cancel: &CancellationToken,
    ) -> Result<Response<Incoming>, HttpxError> {
        if url.scheme() != "https" && url.scheme() != "http" {
            return Err(transport_error(
                tracker,
                invalid("unsupported URL scheme"),
                ErrInfo::default(),
            ));
        }
        if !url.username().is_empty() || url.password().is_some() {
            return Err(transport_error(
                tracker,
                invalid("URL userinfo is not allowed"),
                ErrInfo::default(),
            ));
        }
        let host = url
            .host_str()
            .ok_or_else(|| transport_error(tracker, invalid("missing host"), ErrInfo::default()))?
            .trim_start_matches('[')
            .trim_end_matches(']');
        let port = url
            .port_or_known_default()
            .filter(|p| *p != 0)
            .ok_or_else(|| transport_error(tracker, invalid("invalid port"), ErrInfo::default()))?;
        tracker.step(Event::DnsStart);
        let resolved = tokio::select! { _=cancel.cancelled() => return Err(transport_error(tracker, std::io::Error::new(std::io::ErrorKind::Interrupted, "request cancelled"), ErrInfo { is_context: true, is_dns: false })), result=tokio::net::lookup_host((host,port)) => result };
        let addrs = match resolved {
            Ok(addrs) => {
                tracker.step(Event::DnsDone(true));
                addrs.collect::<Vec<_>>()
            }
            Err(e) => {
                tracker.step(Event::DnsDone(false));
                return Err(transport_error(
                    tracker,
                    e,
                    ErrInfo {
                        is_dns: true,
                        is_context: false,
                    },
                ));
            }
        };
        tracker.step(Event::ConnectStart);
        let guard = self.options.ip_guard.as_deref();
        let dialed = tokio::select! { _=cancel.cancelled() => return Err(transport_error(tracker, std::io::Error::new(std::io::ErrorKind::Interrupted, "request cancelled"), ErrInfo { is_context: true, is_dns: false })), result=dial_validated(guard, url, &addrs, TcpStream::connect) => result? };
        let stream = match dialed {
            Ok(s) => {
                tracker.step(Event::ConnectDone(true));
                s
            }
            Err(e) => {
                tracker.step(Event::ConnectDone(false));
                return Err(transport_error(tracker, e, ErrInfo::default()));
            }
        };
        let uri = if let Some(query) = url.query() {
            format!("{}?{}", url.path(), query)
        } else {
            url.path().to_string()
        };
        let mut req = Request::builder()
            .method(method.clone())
            .uri(uri)
            .body(Full::new(data))
            .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
        *req.headers_mut() = headers.clone();
        if !req.headers().contains_key(HOST) {
            let host_header = if url.port().is_some() {
                format!("{}:{}", url.host_str().unwrap_or_default(), port)
            } else {
                url.host_str().unwrap_or_default().to_owned()
            };
            req.headers_mut().insert(
                HOST,
                host_header
                    .parse()
                    .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?,
            );
        }
        if url.scheme() == "https" {
            tracker.step(Event::TlsStart);
            let config = self.tls_config();
            let name = rustls_pki_types::ServerName::try_from(host.to_owned())
                .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
            let tls = tokio::select! { _=cancel.cancelled() => return Err(transport_error(tracker, std::io::Error::new(std::io::ErrorKind::Interrupted, "request cancelled"), ErrInfo { is_context: true, is_dns: false })), result=TlsConnector::from(config).connect(name,stream) => result };
            let tls = match tls {
                Ok(v) => {
                    tracker.step(Event::TlsDone);
                    v
                }
                Err(e) => {
                    tracker.step(Event::TlsFailed);
                    return Err(transport_error(tracker, e, ErrInfo::default()));
                }
            };
            self.send_http(TokioIo::new(tls), req, tracker, cancel)
                .await
        } else {
            self.send_http(TokioIo::new(stream), req, tracker, cancel)
                .await
        }
    }
    async fn send_http<T>(
        &self,
        io: TokioIo<T>,
        req: Request<Full<Bytes>>,
        tracker: &mut DispatchTracker,
        cancel: &CancellationToken,
    ) -> Result<Response<Incoming>, HttpxError>
    where
        T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let (mut sender, connection) = hyper::client::conn::http1::handshake(io)
            .await
            .map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
        tokio::spawn(async move {
            let _ = connection.await;
        });
        tracker.step(Event::ConnHandedOver(false));
        let wait = async {
            if let Some(duration) = self.options.header_timeout {
                timeout(duration, sender.send_request(req))
                    .await
                    .map_err(|_| {
                        std::io::Error::new(std::io::ErrorKind::TimedOut, "response header timeout")
                    })?
                    .map_err(std::io::Error::other)
            } else {
                sender
                    .send_request(req)
                    .await
                    .map_err(std::io::Error::other)
            }
        };
        let result = tokio::select! { _=cancel.cancelled() => return Err(transport_error(tracker, std::io::Error::new(std::io::ErrorKind::Interrupted, "request cancelled"), ErrInfo { is_context: true, is_dns: false })), result=wait => result };
        let response = result.map_err(|e| transport_error(tracker, e, ErrInfo::default()))?;
        tracker.step(Event::GotFirstResponseByte);
        Ok(response)
    }
}
impl HttpDoer for HttpxClient {
    fn execute<'a>(
        &'a self,
        request: Request<Bytes>,
        cancel: &'a CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<Response<Incoming>, HttpxError>> + Send + 'a>> {
        Box::pin(async move {
            let mut tracker = DispatchTracker {
                observer_attached: true,
                pre_canceled: cancel.is_cancelled(),
                ..Default::default()
            };
            if tracker.pre_canceled {
                return Err(transport_error(
                    &tracker,
                    std::io::Error::new(std::io::ErrorKind::Interrupted, "request cancelled"),
                    ErrInfo {
                        is_context: true,
                        is_dns: false,
                    },
                ));
            }
            if let Some(duration) = self.options.timeout {
                match timeout(duration, self.perform(request, cancel, &mut tracker)).await {
                    Ok(result) => result,
                    Err(error) => Err(transport_error(
                        &tracker,
                        error,
                        ErrInfo {
                            is_context: true,
                            is_dns: false,
                        },
                    )),
                }
            } else {
                self.perform(request, cancel, &mut tracker).await
            }
        })
    }
}
#[cfg(test)]
mod tests;

#[cfg(test)]
mod endpoint_guard_tests {
    use super::*;
    use std::{net::IpAddr, sync::Mutex};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct Guard(Mutex<Vec<(Url, IpAddr, u16)>>);
    impl IpGuard for Guard {
        fn validate_ip(&self, _: IpAddr) -> Result<(), HttpxError> {
            Ok(())
        }
        fn validate_endpoint_ip(&self, url: &Url, ip: IpAddr, port: u16) -> Result<(), HttpxError> {
            self.0.lock().unwrap().push((url.clone(), ip, port));
            if url.path() == "/blocked" {
                Err(HttpxError::SsrfBlocked { ip })
            } else {
                Ok(())
            }
        }
    }
    #[tokio::test]
    async fn endpoint_guard_blocks_redirect_before_dial() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert!(socket.read(&mut buf).await.unwrap() > 0);
            let response = format!(
                "HTTP/1.1 302 Found\r\nLocation: https://{address}/blocked\r\nContent-Length: 0\r\n\r\n"
            );
            socket.write_all(response.as_bytes()).await.unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(200), listener.accept())
                    .await
                    .is_err()
            );
        });
        let guard = Arc::new(Guard::default());
        let client = HttpxClient::new(ClientOptions {
            ip_guard: Some(guard.clone()),
            redirect: RedirectPolicy::Follow(crate::RedirectRules::default()),
            ..Default::default()
        });
        let request = Request::get(format!("http://{address}/start"))
            .body(Bytes::new())
            .unwrap();
        assert!(matches!(
            client.execute(request, &CancellationToken::new()).await,
            Err(HttpxError::SsrfBlocked { .. })
        ));
        server.await.unwrap();
        let calls = guard.0.lock().unwrap();
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[1].0.path(), "/blocked");
        assert_eq!(calls[1].1, address.ip());
        assert_eq!(calls[1].2, address.port());
    }
}
