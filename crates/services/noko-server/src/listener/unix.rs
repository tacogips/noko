//! Private Unix-domain transport for the HTTP application.
use super::{
    AcceptAction, ConnectionLimits, Peer, SHUTDOWN_GRACE, accept_action, serve_connection,
};
use crate::application::HttpApplication;
use std::{
    io,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt},
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio::{net::UnixListener, task::JoinSet, time::timeout};
use tokio_util::sync::CancellationToken;

/// Bind a private socket, replacing only a stale socket owned by the effective user.
pub fn bind_private_unix(path: impl AsRef<Path>) -> io::Result<UnixListener> {
    let path = path.as_ref();
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            if !metadata.file_type().is_socket()
                || metadata.uid() != rustix::process::geteuid().as_raw()
            {
                return Err(io::Error::new(
                    io::ErrorKind::AlreadyExists,
                    "path is not an owned socket",
                ));
            }
            match std::os::unix::net::UnixStream::connect(path) {
                Ok(_) => return Err(io::Error::new(io::ErrorKind::AddrInUse, "socket is active")),
                Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {}
                Err(error) => return Err(error),
            }
            std::fs::remove_file(path)?;
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    let listener = UnixListener::bind(path)?;
    if let Err(error) = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)) {
        let _ = std::fs::remove_file(path);
        return Err(error);
    }
    Ok(listener)
}

/// Serve same-user Unix peers using the same request and shutdown limits as TCP.
pub async fn serve_unix(
    listener: UnixListener,
    application: Arc<HttpApplication>,
    limits: ConnectionLimits,
    shutdown: CancellationToken,
) -> io::Result<()> {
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
            _ = tasks.join_next(), if !tasks.is_empty() => {},
            next = listener.accept(), if tasks.len() < maximum => {
                let (stream, _) = match next {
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
                let Ok(credential) = stream.peer_cred() else { continue };
                let uid = credential.uid();
                if uid != rustix::process::geteuid().as_raw() { continue; }
                tasks.spawn(serve_connection(stream, Peer::Unix { uid }, None, read_timeout, router.clone(), connections.child_token()));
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
