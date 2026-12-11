//! One-shot public network HTTP transport.
use bytes::Bytes;
use http::{
    Request, Response,
    header::{CONNECTION, HOST},
};
use http_body_util::{BodyExt, Full};
use hyper_util::rt::TokioIo;
use std::{
    future::Future,
    io,
    net::SocketAddr,
    sync::{Arc, OnceLock},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpStream, lookup_host},
    time::timeout,
};
use tokio_rustls::TlsConnector;
use url::Url;

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

/// Bounds on each phase in which a remote peer can stall a request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Timeouts {
    /// Name resolution, and separately the TCP connection.
    pub connect: Duration,
    /// The TLS handshake.
    pub tls: Duration,
    /// The wait for response headers, and for each following body frame.
    pub read: Duration,
}

impl Default for Timeouts {
    fn default() -> Self {
        Self {
            connect: Duration::from_secs(10),
            tls: Duration::from_secs(10),
            read: Duration::from_secs(30),
        }
    }
}

async fn within<T>(
    limit: Duration,
    message: &'static str,
    future: impl Future<Output = T>,
) -> io::Result<T> {
    timeout(limit, future)
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, message))
}

/// The Web PKI client configuration, built once per process.
fn tls_config() -> Arc<rustls::ClientConfig> {
    static CONFIG: OnceLock<Arc<rustls::ClientConfig>> = OnceLock::new();
    Arc::clone(CONFIG.get_or_init(|| {
        let roots =
            rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        Arc::new(
            rustls::ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        )
    }))
}

/// A single HTTP/1 request, with no redirect following or replay.
/// Every resolved address must be public before a connection is attempted.
pub async fn send_public(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    send_standalone(
        url,
        request,
        limit,
        crate::ssrf::ExecContext::WorkflowPlugin,
        false,
    )
    .await
}

/// Send a request with an explicit execution context and private-network opt-in.
pub async fn send_standalone(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
    context: crate::ssrf::ExecContext,
    allow_private: bool,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    send_bounded(
        url,
        request,
        limit,
        context,
        allow_private,
        Timeouts::default(),
    )
    .await
}

/// Send a request with one deadline applied to every phase and to the whole exchange.
pub async fn send_standalone_with_timeout(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
    context: crate::ssrf::ExecContext,
    allow_private: bool,
    deadline: Duration,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    let phases = Timeouts {
        connect: deadline,
        tls: deadline,
        read: deadline,
    };
    timeout(
        deadline,
        send_bounded(url, request, limit, context, allow_private, phases),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "request timed out"))?
}

/// [`send_standalone`] with caller-chosen phase timeouts.
pub async fn send_bounded(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
    context: crate::ssrf::ExecContext,
    allow_private: bool,
    timeouts: Timeouts,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    crate::ssrf::check_backend(context, crate::ssrf::BackendKind::DirectHttp, allow_private)
        .map_err(|_| invalid("private network forbidden"))?;
    if allow_private
        && !matches!(
            context,
            crate::ssrf::ExecContext::StandaloneCli {
                allow_private: true
            }
        )
    {
        return Err(invalid("private network forbidden").into());
    }
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(invalid("invalid URL").into());
    }
    let host = url
        .host_str()
        .ok_or_else(|| invalid("missing host"))?
        .trim_start_matches('[')
        .trim_end_matches(']');
    let port = url
        .port_or_known_default()
        .filter(|v| *v != 0)
        .ok_or_else(|| invalid("invalid port"))?;
    let addresses: Vec<SocketAddr> = within(
        timeouts.connect,
        "DNS lookup timed out",
        lookup_host((host, port)),
    )
    .await??
    .take(129)
    .collect();
    let ips: Vec<_> = addresses.iter().map(SocketAddr::ip).collect();
    let pinned = if allow_private {
        if ips.is_empty() || ips.len() > 128 {
            return Err(invalid("invalid DNS response").into());
        }
        ips[0]
    } else {
        crate::ssrf::check_all_addrs(&ips).map_err(|_| invalid("non-public DNS response"))?
    };
    let addr = addresses
        .first()
        .ok_or_else(|| invalid("no DNS addresses"))?;
    let stream = within(
        timeouts.connect,
        "connect timed out",
        TcpStream::connect(addr),
    )
    .await??;
    if stream.peer_addr()?.ip() != pinned {
        return Err(invalid("peer address differs from pin").into());
    }
    let (parts, body) = request.into_parts();
    let target = match url.query() {
        Some(query) => format!("{}?{query}", url.path()),
        None => url.path().to_owned(),
    };
    let mut outbound = Request::builder()
        .method(parts.method)
        .uri(target)
        .body(Full::new(body))?;
    *outbound.headers_mut() = parts.headers;
    if !outbound.headers().contains_key(HOST) {
        let host_value = match url.port() {
            Some(port) => format!("{}:{port}", url.host_str().unwrap_or_default()),
            None => url.host_str().unwrap_or_default().to_owned(),
        };
        outbound.headers_mut().insert(HOST, host_value.parse()?);
    }
    outbound
        .headers_mut()
        .insert(CONNECTION, http::HeaderValue::from_static("close"));
    if url.scheme() == "https" {
        let server_name = rustls_pki_types::ServerName::try_from(host.to_owned())?;
        let tls = within(
            timeouts.tls,
            "TLS handshake timed out",
            TlsConnector::from(tls_config()).connect(server_name, stream),
        )
        .await??;
        exchange(tls, outbound, limit, timeouts.read).await
    } else {
        exchange(stream, outbound, limit, timeouts.read).await
    }
}

async fn exchange<T>(
    stream: T,
    request: Request<Full<Bytes>>,
    limit: usize,
    read: Duration,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>>
where
    T: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (mut sender, connection) =
        hyper::client::conn::http1::handshake(TokioIo::new(stream)).await?;
    // Abort the connection task even when this future is dropped mid-exchange.
    struct AbortOnDrop(tokio::task::JoinHandle<()>);
    impl Drop for AbortOnDrop {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let _task = AbortOnDrop(tokio::spawn(async move {
        let _ = connection.await;
    }));
    async {
        let response = within(read, "response timed out", sender.send_request(request)).await??;
        let (parts, mut body) = response.into_parts();
        let mut output = Vec::new();
        while let Some(frame) = within(read, "response body timed out", body.frame()).await? {
            if let Ok(data) = frame?.into_data() {
                if data.len() > limit.saturating_sub(output.len()) {
                    return Err(invalid("response exceeds byte limit").into());
                }
                output.extend_from_slice(&data);
            }
        }
        Ok(Response::from_parts(parts, output))
    }
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ssrf::ExecContext;
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    const SHORT: Timeouts = Timeouts {
        connect: Duration::from_secs(5),
        tls: Duration::from_millis(100),
        read: Duration::from_millis(100),
    };

    /// Accept one connection, send `reply`, then stall with the socket open.
    async fn stalled_server(reply: &'static str) -> SocketAddr {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            stream.write_all(reply.as_bytes()).await.unwrap();
            std::future::pending::<()>().await;
        });
        address
    }

    async fn failure(url: String) -> String {
        let url = Url::parse(&url).unwrap();
        let send = send_bounded(
            &url,
            Request::new(Bytes::new()),
            1024,
            ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
            SHORT,
        );
        timeout(Duration::from_secs(10), send)
            .await
            .expect("request must be bounded")
            .unwrap_err()
            .to_string()
    }

    #[tokio::test]
    async fn stalled_phases_time_out() {
        let silent = stalled_server("").await;
        assert_eq!(
            failure(format!("http://{silent}/")).await,
            "response timed out"
        );
        let partial = stalled_server("HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nabc").await;
        assert_eq!(
            failure(format!("http://{partial}/")).await,
            "response body timed out"
        );
        let handshake = stalled_server("").await;
        assert_eq!(
            failure(format!("https://{handshake}/")).await,
            "TLS handshake timed out"
        );
    }

    #[tokio::test]
    async fn stalled_response_headers_time_out() {
        use tokio::io::AsyncReadExt;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let peer = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 1024];
            let _ = socket.read(&mut buf).await;
            tokio::time::sleep(Duration::from_secs(2)).await;
        });
        let url = Url::parse(&format!("http://{addr}/")).unwrap();
        let result = send_standalone_with_timeout(
            &url,
            Request::new(Bytes::new()),
            1024,
            ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
            Duration::from_millis(100),
        )
        .await;
        assert!(result.is_err());
        peer.abort();
    }

    #[test]
    fn tls_configuration_is_built_once() {
        assert!(Arc::ptr_eq(&tls_config(), &tls_config()));
    }
}
