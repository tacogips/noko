//! Loopback HTTP listener for the OAuth redirect.

use crate::{OAuthError, QueryItem, RequestError, parse_query};
use noko_clock::Clock;
use std::{
    collections::VecDeque,
    io,
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpSocket, TcpStream},
    sync::Mutex,
    task::{AbortHandle, JoinSet},
};
use tokio_util::sync::CancellationToken;

/// Connections read concurrently; the oldest is dropped to admit a newer one,
/// so idle sockets can never keep the callback out.
const MAX_CONNECTIONS: usize = 16;

pub struct LoopbackConfig {
    pub host: String,
    pub port: u16,
    pub allow_non_loopback: bool,
    /// Limit for the request line and headers of one connection.
    pub max_request_bytes: usize,
}
pub struct LoopbackListener {
    listener: TcpListener,
    max_request_bytes: usize,
    callback_path: Option<Arc<str>>,
    // Kept between `accept_once` calls so that a request still being read when
    // one call returns is not lost.
    connections: Mutex<Connections>,
}
pub struct CallbackConn {
    stream: TcpStream,
}
#[derive(Debug)]
pub struct CallbackRequest {
    pub target: String,
    pub query: Vec<QueryItem>,
}

type Accepted = (CallbackConn, Result<CallbackRequest, RequestError>);

#[derive(Default)]
struct Connections {
    tasks: JoinSet<Option<Accepted>>,
    live: VecDeque<AbortHandle>,
}

impl Connections {
    fn admit(&mut self, stream: TcpStream, limit: usize, callback_path: Option<Arc<str>>) {
        self.live.retain(|handle| !handle.is_finished());
        if self.live.len() >= MAX_CONNECTIONS
            && let Some(oldest) = self.live.pop_front()
        {
            oldest.abort();
        }
        self.live
            .push_back(self.tasks.spawn(serve(stream, limit, callback_path)));
    }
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
            callback_path: None,
            connections: Mutex::default(),
        })
    }
    /// Treat only requests whose path (without the query) equals `path` as the
    /// callback. Without this, any request carrying a query string qualifies.
    #[must_use]
    pub fn with_callback_path(mut self, path: impl Into<String>) -> Self {
        self.callback_path = Some(path.into().into());
        self
    }
    pub fn local_addr(&self) -> Result<SocketAddr, OAuthError> {
        self.listener
            .local_addr()
            .map_err(|e| OAuthError::Io(e.to_string()))
    }
    /// Wait for one callback request; `timeout` bounds the whole wait.
    ///
    /// Other traffic is answered and skipped: idle or broken connections,
    /// unreadable requests, `/favicon.ico` and non-callback paths. A request
    /// addressed to the callback is returned even when it is invalid, so the
    /// caller decides how to answer it.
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
            result = self.accept_callback() => result,
        }
    }
    /// Cancel safe: all connection state lives in `self.connections`.
    async fn accept_callback(&self) -> Result<Accepted, OAuthError> {
        let mut connections = self.connections.lock().await;
        loop {
            tokio::select! {
                biased;
                Some(finished) = connections.tasks.join_next(), if !connections.tasks.is_empty() => {
                    // Evicted and skipped connections yield nothing.
                    if let Ok(Some(accepted)) = finished {
                        return Ok(accepted);
                    }
                }
                incoming = self.listener.accept() => match incoming {
                    Ok((stream, _)) => connections.admit(
                        stream,
                        self.max_request_bytes,
                        self.callback_path.clone(),
                    ),
                    // The peer gave up before we accepted it.
                    Err(e) if matches!(
                        e.kind(),
                        io::ErrorKind::ConnectionAborted
                            | io::ErrorKind::ConnectionReset
                            | io::ErrorKind::Interrupted
                    ) => {}
                    Err(e) => return Err(OAuthError::Io(e.to_string())),
                },
            }
        }
    }
}

enum Inbound {
    Callback(Result<CallbackRequest, RequestError>),
    Skip { status: u16, body: &'static str },
    Closed,
}

/// Read one connection; `None` means it was not the callback.
async fn serve(
    stream: TcpStream,
    limit: usize,
    callback_path: Option<Arc<str>>,
) -> Option<Accepted> {
    let mut conn = CallbackConn { stream };
    match read_request(&mut conn.stream, limit, callback_path.as_deref()).await {
        Inbound::Callback(request) => Some((conn, request)),
        Inbound::Skip { status, body } => {
            // Best effort: a failed reply to unrelated traffic changes nothing.
            let _ = conn.respond(status, "text/plain", body).await;
            None
        }
        Inbound::Closed => None,
    }
}

async fn read_request(
    stream: &mut TcpStream,
    limit: usize,
    callback_path: Option<&str>,
) -> Inbound {
    let mut reader = BufReader::new(stream).take(u64::try_from(limit).unwrap_or(u64::MAX));
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        let Ok(count) = reader.read_until(b'\n', &mut head).await else {
            return Inbound::Closed;
        };
        if head.ends_with(b"\r\n\r\n") {
            break;
        }
        if reader.limit() == 0 {
            return if addressed_to_callback(&head, callback_path) {
                Inbound::Callback(Err(RequestError::HeadTooLarge))
            } else {
                Inbound::Skip {
                    status: 431,
                    body: "Request too large.",
                }
            };
        }
        if count == 0 || !head.ends_with(b"\n") {
            return Inbound::Closed;
        }
    }
    if addressed_to_callback(&head, callback_path) {
        Inbound::Callback(parse_head(&head))
    } else {
        Inbound::Skip {
            status: 404,
            body: "Not found.",
        }
    }
}

/// Whether the request line, possibly truncated by the size limit, names the
/// callback.
fn addressed_to_callback(head: &[u8], callback_path: Option<&str>) -> bool {
    let (line, complete) = match head.windows(2).position(|pair| pair == b"\r\n") {
        Some(end) => (&head[..end], true),
        None => (head, false),
    };
    let parts: Vec<&[u8]> = line.split(|b| *b == b' ').collect();
    let (Some(method), Some(target)) = (parts.first(), parts.get(1)) else {
        return false;
    };
    if method.is_empty() || !target.starts_with(b"/") {
        return false;
    }
    if complete && !(parts.len() == 3 && parts[2].starts_with(b"HTTP/")) {
        return false;
    }
    let query_start = target.iter().position(|b| *b == b'?');
    // A truncated target without `?` or a following space has an unknown path.
    if !complete && parts.len() < 3 && query_start.is_none() {
        return false;
    }
    let path = &target[..query_start.unwrap_or(target.len())];
    path != b"/favicon.ico"
        && match callback_path {
            Some(expected) => path == expected.as_bytes(),
            None => query_start.is_some(),
        }
}

fn parse_head(head: &[u8]) -> Result<CallbackRequest, RequestError> {
    let text = std::str::from_utf8(head).map_err(|_| RequestError::InvalidUtf8)?;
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
