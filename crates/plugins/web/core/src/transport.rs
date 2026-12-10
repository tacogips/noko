//! One-shot public network HTTP transport.
use bytes::Bytes;
use http::{
    Request, Response,
    header::{CONNECTION, HOST},
};
use http_body_util::{BodyExt, Full};
use hyper_util::rt::TokioIo;
use std::{io, net::SocketAddr, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpStream, lookup_host},
};
use tokio_rustls::TlsConnector;
use url::Url;

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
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
    send_standalone_with_timeout(
        url,
        request,
        limit,
        context,
        allow_private,
        Duration::from_secs(30),
    )
    .await
}

/// Send a request with a deadline applied to connection, headers, and the whole exchange.
pub async fn send_standalone_with_timeout(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
    context: crate::ssrf::ExecContext,
    allow_private: bool,
    timeout: Duration,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>> {
    tokio::time::timeout(
        timeout,
        send_inner(url, request, limit, context, allow_private, timeout),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "request timed out"))?
}

async fn send_inner(
    url: &Url,
    request: Request<Bytes>,
    limit: usize,
    context: crate::ssrf::ExecContext,
    allow_private: bool,
    timeout: Duration,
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
    let addresses: Vec<SocketAddr> = lookup_host((host, port)).await?.take(129).collect();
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
    let stream = tokio::time::timeout(timeout, TcpStream::connect(addr)).await??;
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
        let roots =
            rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let config = rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth();
        let server_name = rustls_pki_types::ServerName::try_from(host.to_owned())?;
        let tls = TlsConnector::from(Arc::new(config))
            .connect(server_name, stream)
            .await?;
        exchange(tls, outbound, limit, timeout).await
    } else {
        exchange(stream, outbound, limit, timeout).await
    }
}

async fn exchange<T>(
    stream: T,
    request: Request<Full<Bytes>>,
    limit: usize,
    timeout: Duration,
) -> Result<Response<Vec<u8>>, Box<dyn std::error::Error + Send + Sync>>
where
    T: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (mut sender, connection) =
        hyper::client::conn::http1::handshake(TokioIo::new(stream)).await?;
    struct AbortOnDrop(tokio::task::JoinHandle<()>);
    impl Drop for AbortOnDrop {
        fn drop(&mut self) {
            self.0.abort();
        }
    }
    let task = tokio::spawn(async move {
        let _ = connection.await;
    });
    let _task = AbortOnDrop(task);
    async {
        let response = tokio::time::timeout(timeout, sender.send_request(request)).await??;
        let (parts, mut body) = response.into_parts();
        let mut output = Vec::new();
        while let Some(frame) = body.frame().await {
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
    use tokio::io::AsyncReadExt;

    #[tokio::test]
    async fn stalled_response_headers_time_out() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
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
            crate::ssrf::ExecContext::StandaloneCli {
                allow_private: true,
            },
            true,
            Duration::from_millis(100),
        )
        .await;
        assert!(result.is_err());
        peer.abort();
    }
}
