use crate::{OAuthError, QueryItem, RequestError, parse_query};
use noko_clock::Clock;
use std::{
    net::{IpAddr, SocketAddr},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpSocket, TcpStream},
};
use tokio_util::sync::CancellationToken;

pub struct LoopbackConfig {
    pub host: String,
    pub port: u16,
    pub allow_non_loopback: bool,
    pub max_request_bytes: usize,
}
pub struct LoopbackListener {
    listener: TcpListener,
    max_request_bytes: usize,
}
pub struct CallbackConn {
    stream: TcpStream,
}
#[derive(Debug)]
pub struct CallbackRequest {
    pub target: String,
    pub query: Vec<QueryItem>,
}
impl LoopbackListener {
    pub async fn bind(cfg: LoopbackConfig) -> Result<Self, OAuthError> {
        let ip: IpAddr = cfg
            .host
            .parse()
            .map_err(|_| OAuthError::InvalidInput("host must be a literal IP address".into()))?;
        match ip {
            IpAddr::V4(v4) if cfg.allow_non_loopback || v4.is_loopback() => {}
            IpAddr::V6(v6) if v6.is_loopback() => {}
            _ => return Err(OAuthError::InvalidInput("host is not allowed".into())),
        }
        let socket = match ip {
            IpAddr::V4(_) => TcpSocket::new_v4(),
            IpAddr::V6(_) => TcpSocket::new_v6(),
        }
        .map_err(|e| OAuthError::Io(e.to_string()))?;
        socket
            .set_reuseaddr(true)
            .map_err(|e| OAuthError::Io(e.to_string()))?;
        socket
            .bind(SocketAddr::new(ip, cfg.port))
            .map_err(|e| OAuthError::Io(e.to_string()))?;
        let listener = socket
            .listen(128)
            .map_err(|e| OAuthError::Io(e.to_string()))?;
        Ok(Self {
            listener,
            max_request_bytes: cfg.max_request_bytes,
        })
    }
    pub fn local_addr(&self) -> Result<SocketAddr, OAuthError> {
        self.listener
            .local_addr()
            .map_err(|e| OAuthError::Io(e.to_string()))
    }
    pub async fn accept_once(
        &self,
        clock: &dyn Clock,
        timeout: Duration,
        cancel: CancellationToken,
    ) -> Result<(CallbackConn, Result<CallbackRequest, RequestError>), OAuthError> {
        tokio::select! {
            biased;
            () = cancel.cancelled() => Err(OAuthError::Cancelled),
            () = clock.sleep(timeout) => Err(OAuthError::Io("callback timeout".into())),
            result = self.accept_and_read() => result,
        }
    }
    async fn accept_and_read(
        &self,
    ) -> Result<(CallbackConn, Result<CallbackRequest, RequestError>), OAuthError> {
        let (mut stream, _) = self
            .listener
            .accept()
            .await
            .map_err(|e| OAuthError::Io(e.to_string()))?;
        let result = read_head(&mut stream, self.max_request_bytes).await;
        Ok((CallbackConn { stream }, result))
    }
}
async fn read_head(stream: &mut TcpStream, limit: usize) -> Result<CallbackRequest, RequestError> {
    let mut head = Vec::new();
    let mut byte = [0];
    loop {
        if head.len() >= limit {
            return Err(RequestError::HeadTooLarge);
        }
        let n = stream
            .read(&mut byte)
            .await
            .map_err(|e| RequestError::Io(e.to_string()))?;
        if n == 0 {
            return Err(RequestError::IncompleteHead);
        }
        head.push(byte[0]);
        if head.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let text = std::str::from_utf8(&head).map_err(|_| RequestError::InvalidUtf8)?;
    let line = text
        .split("\r\n")
        .next()
        .ok_or(RequestError::MalformedRequestLine)?;
    let parts: Vec<_> = line.split(' ').collect();
    if parts.len() != 3 || parts.iter().any(|part| part.is_empty()) {
        return Err(RequestError::MalformedRequestLine);
    }
    if parts[0] != "GET" {
        return Err(RequestError::UnsupportedMethod);
    }
    if !matches!(parts[2], "HTTP/1.1" | "HTTP/1.0") {
        return Err(RequestError::UnsupportedVersion);
    }
    Ok(CallbackRequest {
        target: parts[1].into(),
        query: parse_query(parts[1])?,
    })
}
impl CallbackConn {
    pub async fn respond(
        mut self,
        status: u16,
        content_type: &str,
        body: &str,
    ) -> Result<(), OAuthError> {
        if content_type.contains(['\r', '\n']) {
            return Err(OAuthError::InvalidInput("invalid content type".into()));
        }
        let response = format!(
            "HTTP/1.1 {status} Response\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        self.stream
            .write_all(response.as_bytes())
            .await
            .map_err(|e| OAuthError::Io(e.to_string()))
    }
}
