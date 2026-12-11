//! Bounded HTTP/1 listener for the Axum application.

use std::{
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};

use axum::{Extension, Router};
use hyper::server::conn::http1;
use hyper_util::{rt::TokioIo, service::TowerToHyperService};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpListener,
    task::JoinSet,
    time::{Instant, timeout, timeout_at},
};
use tokio_util::sync::CancellationToken;

use crate::application::{Connection, HttpApplication};

#[cfg(unix)]
mod unix;
mod wire;
#[cfg(unix)]
pub use unix::{bind_private_unix, serve_unix};

enum Peer {
    Tcp(SocketAddr),
    #[cfg(unix)]
    Unix {
        uid: u32,
    },
}

impl Peer {
    fn address(self) -> SocketAddr {
        match self {
            Self::Tcp(address) => address,
            #[cfg(unix)]
            Self::Unix { uid: _uid } => SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
        }
    }
}
use wire::{Head, PolicyIo, read_head, write_error};

/// Raw request line and headers budget, including their final CRLF separator.
pub const HTTP_MAX_HEADER_BYTES: usize = 32 * 1024;
const SHUTDOWN_GRACE: Duration = Duration::from_secs(5);
const ERROR_WRITE_TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Debug, PartialEq, Eq)]
enum AcceptAction {
    Continue,
    Backoff,
    Fatal,
}

fn accept_action(error: &io::Error) -> AcceptAction {
    #[cfg(unix)]
    if matches!(
        rustix::io::Errno::from_io_error(error),
        Some(rustix::io::Errno::MFILE | rustix::io::Errno::NFILE)
    ) {
        return AcceptAction::Backoff;
    }
    match error.kind() {
        io::ErrorKind::ConnectionRefused
        | io::ErrorKind::ConnectionAborted
        | io::ErrorKind::ConnectionReset
        | io::ErrorKind::Interrupted
        | io::ErrorKind::WouldBlock => AcceptAction::Continue,
        _ => AcceptAction::Fatal,
    }
}

#[cfg(test)]
mod accept_action_tests {
    use super::*;

    #[test]
    fn classifies_accept_errors() {
        for kind in [
            io::ErrorKind::ConnectionRefused,
            io::ErrorKind::ConnectionAborted,
            io::ErrorKind::ConnectionReset,
            io::ErrorKind::Interrupted,
            io::ErrorKind::WouldBlock,
        ] {
            assert_eq!(
                accept_action(&io::Error::from(kind)),
                AcceptAction::Continue
            );
        }
        #[cfg(unix)]
        for errno in [rustix::io::Errno::MFILE, rustix::io::Errno::NFILE] {
            assert_eq!(
                accept_action(&io::Error::from_raw_os_error(errno.raw_os_error())),
                AcceptAction::Backoff
            );
        }
        assert_eq!(
            accept_action(&io::Error::from(io::ErrorKind::PermissionDenied)),
            AcceptAction::Fatal
        );
    }
}

/// Bounds applied to the TCP listener and each request read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConnectionLimits {
    pub max_connections: usize,
    pub request_read_timeout: Duration,
}

impl Default for ConnectionLimits {
    fn default() -> Self {
        Self {
            max_connections: 128,
            request_read_timeout: Duration::from_secs(15),
        }
    }
}

/// Parse a bind address without resolving caller-supplied DNS hostnames.
pub fn bind_address(host: &str, port: u16) -> io::Result<SocketAddr> {
    let invalid = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a literal IP or localhost and a nonzero port",
        )
    };
    let ip = if host == "localhost" {
        IpAddr::V4(Ipv4Addr::LOCALHOST)
    } else {
        host.parse().map_err(|_| invalid())?
    };
    if port == 0 {
        return Err(invalid());
    }
    Ok(SocketAddr::new(ip, port))
}

/// Serve a bound listener. Each connection handles a single bounded HTTP request.
///
/// Cancellation stops new connections, delivers a stopping error to pending
/// requests where possible, and bounds the time spent draining connections.
pub async fn serve(
    listener: TcpListener,
    application: Arc<HttpApplication>,
    limits: ConnectionLimits,
    shutdown: CancellationToken,
) -> io::Result<()> {
    let bound_port = Some(listener.local_addr()?.port());
    let maximum = limits.max_connections.max(1);
    let read_timeout = limits
        .request_read_timeout
        .clamp(Duration::from_millis(10), Duration::from_secs(300));
    let router = application.router();
    let connections = shutdown.child_token();
    let mut tasks = JoinSet::new();
    let result = loop {
        tokio::select! {
            biased;
            () = shutdown.cancelled() => break Ok(()),
            _ = tasks.join_next(), if !tasks.is_empty() => {}
            next = listener.accept(), if tasks.len() < maximum => {
                let (stream, peer) = match next {
                    Ok(next) => next,
                    Err(error) => match accept_action(&error) {
                        AcceptAction::Continue => continue,
                        AcceptAction::Backoff => {
                            tokio::select! {
                                () = shutdown.cancelled() => break Ok(()),
                                () = tokio::time::sleep(Duration::from_millis(50)) => continue,
                            }
                        }
                        AcceptAction::Fatal => break Err(error),
                    },
                };
                tasks.spawn(serve_connection(stream, Peer::Tcp(peer), bound_port, read_timeout, router.clone(), connections.child_token()));
            }
        }
    };
    drop(listener);
    connections.cancel();
    if timeout(SHUTDOWN_GRACE, async {
        while tasks.join_next().await.is_some() {}
    })
    .await
    .is_err()
    {
        tasks.shutdown().await;
    }
    result
}

async fn serve_connection<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    peer: Peer,
    bound_port: Option<u16>,
    read_timeout: Duration,
    router: Router,
    cancelled: CancellationToken,
) {
    let deadline = Instant::now() + read_timeout;
    let read = tokio::select! {
        biased;
        () = cancelled.cancelled() => Head::Stopping,
        result = timeout_at(deadline, read_head(&mut stream)) => match result {
            Ok(Ok(head)) => head,
            Ok(Err(_)) => return,
            Err(_) => Head::TimedOut,
        },
    };
    let prefix = match read {
        Head::Ready(bytes) => bytes,
        Head::Eof => return,
        error => {
            let _ = timeout(ERROR_WRITE_TIMEOUT, write_error(&mut stream, error)).await;
            return;
        }
    };
    let io = TokioIo::new(PolicyIo::new(stream, prefix));
    let service = TowerToHyperService::new(router.layer(Extension(Connection {
        peer: peer.address(),
        bound_port,
        deadline,
        cancelled,
    })));
    if let Ok(parts) = http1::Builder::new()
        .keep_alive(false)
        .serve_connection(io, service)
        .without_shutdown()
        .await
    {
        let _ = timeout(ERROR_WRITE_TIMEOUT, parts.io.into_inner().close()).await;
    }
}
