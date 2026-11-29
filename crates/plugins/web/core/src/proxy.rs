//! Loopback HTTP/CONNECT proxy. The caller must separately isolate browser egress.
use std::{io, net::SocketAddr};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, lookup_host},
    time::{Duration, timeout},
};
use tokio_util::sync::CancellationToken;
use url::Url;

const MAX_HEADER: usize = 32 * 1024;
const MAX_BODY: usize = 16 * 1024 * 1024;

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

/// Serve an already-bound loopback listener until cancellation.
/// Browser processes must not be launched unless their direct network egress is independently blocked.
pub async fn serve(listener: TcpListener, cancel: CancellationToken) -> io::Result<()> {
    if !listener.local_addr()?.ip().is_loopback() {
        return Err(invalid("proxy must bind loopback"));
    }
    let mut clients = tokio::task::JoinSet::new();
    loop {
        tokio::select! {
            () = cancel.cancelled() => break,
            accepted = listener.accept() => {
                let (stream, peer) = accepted?;
                if peer.ip().is_loopback() { clients.spawn(async move { let _ = handle(stream).await; }); }
            }
            Some(_) = clients.join_next(), if !clients.is_empty() => {}
        }
    }
    clients.abort_all();
    while clients.join_next().await.is_some() {}
    Ok(())
}

async fn read_head(stream: &mut TcpStream) -> io::Result<(Vec<u8>, Vec<u8>)> {
    let mut bytes = Vec::new();
    loop {
        let mut chunk = [0; 2048];
        let n = timeout(Duration::from_secs(10), stream.read(&mut chunk))
            .await
            .map_err(|_| invalid("header timeout"))??;
        if n == 0 {
            return Err(invalid("incomplete request"));
        }
        bytes.extend_from_slice(&chunk[..n]);
        if let Some(end) = bytes.windows(4).position(|b| b == b"\r\n\r\n") {
            if end + 4 > MAX_HEADER {
                return Err(invalid("header too large"));
            }
            let body = bytes.split_off(end + 4);
            return Ok((bytes, body));
        }
        if bytes.len() > MAX_HEADER {
            return Err(invalid("header too large"));
        }
    }
}

async fn dial(target: &Url) -> io::Result<TcpStream> {
    if !matches!(target.scheme(), "http" | "https")
        || !target.username().is_empty()
        || target.password().is_some()
    {
        return Err(invalid("invalid target"));
    }
    let host = target
        .host_str()
        .ok_or_else(|| invalid("missing host"))?
        .trim_start_matches('[')
        .trim_end_matches(']');
    let port = target
        .port_or_known_default()
        .filter(|p| *p != 0)
        .ok_or_else(|| invalid("invalid port"))?;
    let addrs: Vec<SocketAddr> = lookup_host((host, port)).await?.take(129).collect();
    let ips: Vec<_> = addrs.iter().map(SocketAddr::ip).collect();
    let pin = crate::ssrf::check_all_addrs(&ips).map_err(|_| invalid("non-public target"))?;
    let address = addrs.first().ok_or_else(|| invalid("empty DNS response"))?;
    let stream = timeout(Duration::from_secs(10), TcpStream::connect(address))
        .await
        .map_err(|_| invalid("connect timeout"))??;
    if stream.peer_addr()?.ip() != pin {
        return Err(invalid("peer does not match pin"));
    }
    Ok(stream)
}

async fn handle(mut client: TcpStream) -> io::Result<()> {
    let (head, body) = read_head(&mut client).await?;
    let text = std::str::from_utf8(&head).map_err(|_| invalid("invalid header"))?;
    let mut lines = text.split("\r\n");
    let mut request = lines
        .next()
        .ok_or_else(|| invalid("empty request"))?
        .split_whitespace();
    let method = request.next().ok_or_else(|| invalid("missing method"))?;
    let target = request.next().ok_or_else(|| invalid("missing target"))?;
    let version = request.next().ok_or_else(|| invalid("missing version"))?;
    if request.next().is_some() || !matches!(version, "HTTP/1.0" | "HTTP/1.1") {
        return Err(invalid("invalid request"));
    }
    let connect = method == "CONNECT";
    http::Method::from_bytes(method.as_bytes()).map_err(|_| invalid("invalid method"))?;
    let absolute = if connect {
        format!("https://{target}/")
    } else {
        target.to_owned()
    };
    let authority = absolute
        .split_once("://")
        .and_then(|(_, rest)| rest.split('/').next())
        .ok_or_else(|| invalid("missing authority"))?;
    if authority.contains('@') {
        return Err(invalid("userinfo forbidden"));
    }
    let url = Url::parse(&absolute).map_err(|_| invalid("invalid target"))?;
    if !connect && url.scheme() != "http" {
        return Err(invalid("HTTPS requires CONNECT"));
    }
    let mut forwarded = Vec::new();
    let mut content_length = None;
    for line in lines.filter(|v| !v.is_empty()) {
        let (name, value) = line
            .split_once(':')
            .ok_or_else(|| invalid("invalid header"))?;
        let name = http::header::HeaderName::from_bytes(name.as_bytes())
            .map_err(|_| invalid("invalid header"))?;
        http::HeaderValue::from_str(value.trim()).map_err(|_| invalid("invalid header"))?;
        if name == http::header::TRANSFER_ENCODING {
            return Err(invalid("transfer encoding refused"));
        }
        if name == http::header::CONTENT_LENGTH {
            let length = value
                .trim()
                .parse::<usize>()
                .map_err(|_| invalid("invalid content length"))?;
            if content_length.replace(length).is_some() || length > MAX_BODY {
                return Err(invalid("invalid content length"));
            }
        }
        if matches!(
            name.as_str(),
            "proxy-connection" | "proxy-authorization" | "connection" | "host"
        ) {
            continue;
        }
        forwarded.push(line);
    }
    let length = content_length.unwrap_or(0);
    if body.len() > length || (connect && length != 0) {
        return Err(invalid("invalid request body"));
    }
    let mut upstream = dial(&url).await?;
    if connect {
        client
            .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            .await?;
    } else {
        let path = match url.query() {
            Some(q) => format!("{}?{q}", url.path()),
            None => url.path().to_owned(),
        };
        let host = url.host_str().ok_or_else(|| invalid("missing host"))?;
        let host = match url.port() {
            Some(port) => format!("{host}:{port}"),
            None => host.to_owned(),
        };
        let mut header =
            format!("{method} {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n");
        for line in forwarded {
            header.push_str(line);
            header.push_str("\r\n");
        }
        header.push_str("\r\n");
        upstream.write_all(header.as_bytes()).await?;
        upstream.write_all(&body).await?;
        let mut remaining = length - body.len();
        let mut buffer = [0; 8192];
        while remaining > 0 {
            let limit = remaining.min(buffer.len());
            let n = timeout(Duration::from_secs(10), client.read(&mut buffer[..limit]))
                .await
                .map_err(|_| invalid("body timeout"))??;
            if n == 0 {
                return Err(invalid("incomplete request body"));
            }
            upstream.write_all(&buffer[..n]).await?;
            remaining -= n;
        }
    }
    if connect {
        tokio::io::copy_bidirectional(&mut client, &mut upstream).await?;
    } else {
        tokio::io::copy(&mut upstream, &mut client).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn private_destinations_never_receive_a_connection() {
        let upstream = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_addr = proxy.local_addr().unwrap();
        let port = upstream.local_addr().unwrap().port();
        let cancel = CancellationToken::new();
        let worker = tokio::spawn(serve(proxy, cancel.clone()));
        for request in [
            format!("CONNECT 127.0.0.1:{port} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"),
            format!("GET http://127.0.0.1:{port}/image HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"),
            format!(
                "POST http://127.0.0.1:{port}/submit HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\n\r\nabc"
            ),
        ] {
            let mut client = TcpStream::connect(proxy_addr).await.unwrap();
            client.write_all(request.as_bytes()).await.unwrap();
            let mut result = Vec::new();
            let _ = timeout(Duration::from_secs(2), client.read_to_end(&mut result))
                .await
                .unwrap();
            assert!(result.is_empty());
            assert!(
                timeout(Duration::from_millis(25), upstream.accept())
                    .await
                    .is_err()
            );
        }
        cancel.cancel();
        worker.await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn request_head_preserves_coalesced_body() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap())
            .await
            .unwrap();
        client
            .write_all(b"POST http://example.com/ HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc")
            .await
            .unwrap();
        let (mut server, _) = listener.accept().await.unwrap();
        let (head, mut body) = read_head(&mut server).await.unwrap();
        assert!(head.ends_with(b"\r\n\r\n"));
        while body.len() < 3 {
            let mut remaining = [0; 3];
            let n = server.read(&mut remaining[..3 - body.len()]).await.unwrap();
            assert_ne!(n, 0);
            body.extend_from_slice(&remaining[..n]);
        }
        assert_eq!(body, b"abc");
    }
}
