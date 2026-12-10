//! Feature-gated access to server peer authorization.

/// Exercise server authorization with a supplied peer UID.
#[cfg(unix)]
pub fn authorized_peer(local: u32, expected: u32, actual: u32) -> std::io::Result<()> {
    struct FixedPeer(u32);
    impl crate::server::PeerUid for FixedPeer {
        fn peer_uid(&self, _: &tokio::net::UnixStream) -> std::io::Result<u32> {
            Ok(self.0)
        }
    }
    let (stream, _peer) = tokio::net::UnixStream::pair()?;
    crate::server::authorized_peer(&FixedPeer(actual), &stream, local, expected)
}

/// Exercise the server's real framed CAS handler against an isolated state directory.
#[cfg(unix)]
pub async fn compare_and_set_head(
    path: &std::path::Path,
    head: Option<&str>,
    expected: Option<String>,
    next: String,
) -> std::io::Result<bool> {
    use rustix::fs::{self, Mode, OFlags};
    use std::os::unix::fs::PermissionsExt;
    if let Some(head) = head {
        let file = path.join(".head");
        std::fs::write(&file, head)?;
        std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o600))?;
    }
    let canonical = path.canonicalize()?;
    let root = noko_fsafe::Root::open(&canonical, true, None).map_err(std::io::Error::other)?;
    let dir = fs::open(
        path,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(std::io::Error::other)?;
    let (mut client, mut server) = tokio::net::UnixStream::pair()?;
    let req = crate::Request::CompareAndSetHead {
        schema: 1,
        expected,
        next,
    };
    let request = serde_json::to_vec(&req).map_err(std::io::Error::other)?;
    let server_task = async {
        crate::server::handle(
            &mut server,
            &root,
            &dir,
            rustix::process::geteuid().as_raw(),
        )
        .await
    };
    let client_task = async { crate::write_frame(&mut client, &request).await };
    let (sent, served) = tokio::join!(client_task, server_task);
    sent?;
    if let Err(error) = served {
        return if error.kind() == std::io::ErrorKind::PermissionDenied {
            Ok(false)
        } else {
            Err(error)
        };
    }
    let response: crate::Response = serde_json::from_slice(&crate::read_frame(&mut client).await?)
        .map_err(std::io::Error::other)?;
    Ok(response.ok)
}
