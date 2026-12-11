//! Unix-only trusted-head service.
use crate::{MAX_FRAME, Request, Response, read_frame, verify_peer, write_frame};
use noko_flock::{LockFile, LockMode};
use noko_fsafe::Root;
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::{
    io,
    os::{fd::AsFd, unix::fs::MetadataExt},
    path::{Path, PathBuf},
};
use tokio::net::{UnixListener, UnixStream};

pub(crate) trait PeerUid {
    fn peer_uid(&self, stream: &UnixStream) -> io::Result<u32>;
}

struct KernelPeerUid;
impl PeerUid for KernelPeerUid {
    fn peer_uid(&self, stream: &UnixStream) -> io::Result<u32> {
        Ok(stream.peer_cred()?.uid())
    }
}

pub(crate) fn authorized_peer(
    provider: &impl PeerUid,
    stream: &UnixStream,
    local: u32,
    expected: u32,
) -> io::Result<()> {
    verify_peer(local, expected, provider.peer_uid(stream)?)
}

fn denied() -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, "broker denied")
}
fn other(error: impl std::fmt::Display) -> io::Error {
    io::Error::other(error.to_string())
}

fn checked_dir(path: &Path, uid: u32, mode: u32) -> io::Result<Root> {
    let root = Root::open(path, true, None).map_err(other)?;
    let meta = std::fs::symlink_metadata(path)?;
    if !meta.is_dir()
        || meta.uid() != uid
        || meta.mode() & 0o7777 != mode
        || root.identity().dev != meta.dev()
        || root.identity().ino != meta.ino()
    {
        return Err(denied());
    }
    Ok(root)
}

/// Validated configuration for a dedicated broker process.
#[derive(Debug, Clone)]
pub struct Config {
    /// Private broker state directory.
    pub state_dir: PathBuf,
    /// Socket path in a separate broker-owned directory.
    pub socket: PathBuf,
    /// The sole authorized writer UID.
    pub writer_uid: u32,
}

/// Run the broker until an error occurs or the process is stopped.
pub async fn serve(config: &Config) -> io::Result<()> {
    let uid = rustix::process::geteuid().as_raw();
    if uid == config.writer_uid {
        return Err(denied());
    }
    let root = checked_dir(&config.state_dir, uid, 0o700)?;
    let parent = config.socket.parent().ok_or_else(denied)?;
    let socket_root = checked_dir(parent, uid, 0o750)?;
    let socket_name = config.socket.file_name().ok_or_else(denied)?;
    let socket_dir = fs::open(
        parent,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::empty(),
    )
    .map_err(other)?;
    let socket_dir_stat = fs::fstat(&socket_dir).map_err(other)?;
    if socket_dir_stat.st_dev as u64 != socket_root.identity().dev
        || socket_dir_stat.st_ino as u64 != socket_root.identity().ino
    {
        return Err(denied());
    }
    let state_path = std::fs::canonicalize(&config.state_dir)?;
    let socket_parent = std::fs::canonicalize(parent)?;
    if socket_parent.starts_with(state_path) || config.socket.file_name().is_none() {
        return Err(denied());
    }
    match fs::statat(&socket_dir, socket_name, AtFlags::SYMLINK_NOFOLLOW) {
        Err(error) if error == rustix::io::Errno::NOENT => (),
        _ => return Err(denied()),
    }
    let state_fd = fs::open(
        &config.state_dir,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::empty(),
    )
    .map_err(other)?;
    let state_stat = fs::fstat(&state_fd).map_err(other)?;
    if state_stat.st_dev as u64 != root.identity().dev
        || state_stat.st_ino as u64 != root.identity().ino
    {
        return Err(denied());
    }
    let lock_fd = fs::openat(
        &state_fd,
        ".head.lock",
        OFlags::CREATE | OFlags::RDWR | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
        Mode::RUSR | Mode::WUSR,
    )
    .map_err(other)?;
    let lock_file = std::fs::File::from(lock_fd);
    let lock_meta = lock_file.metadata()?;
    if !lock_meta.is_file()
        || lock_meta.uid() != uid
        || lock_meta.mode() & 0o7777 != 0o600
        || lock_meta.nlink() != 1
    {
        return Err(denied());
    }
    let lock = LockFile::from_file(lock_file);
    lock.try_lock(LockMode::Exclusive)
        .map_err(other)?
        .then_some(())
        .ok_or_else(denied)?;
    let listener = UnixListener::bind(&config.socket)?;
    set_socket_mode(&socket_dir, socket_name, uid, socket_dir_stat.st_gid)?;
    let current_parent = checked_dir(parent, uid, 0o750)?;
    if current_parent.identity() != socket_root.identity() {
        return Err(denied());
    }
    loop {
        let (mut stream, _) = listener.accept().await?;
        if authorized_peer(&KernelPeerUid, &stream, uid, config.writer_uid).is_err() {
            continue;
        }
        let _ = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            handle(&mut stream, &root, &state_fd, uid),
        )
        .await;
    }
}

fn set_socket_mode(dir: impl AsFd, name: &std::ffi::OsStr, uid: u32, gid: u32) -> io::Result<()> {
    let stat = fs::statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(other)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Socket
        || stat.st_uid != uid
        || stat.st_gid != gid
    {
        return Err(denied());
    }
    fs::chmodat(
        dir,
        name,
        Mode::RUSR | Mode::WUSR | Mode::RGRP | Mode::WGRP,
        AtFlags::SYMLINK_NOFOLLOW,
    )
    .map_err(other)
}

pub(crate) async fn handle(
    stream: &mut UnixStream,
    root: &Root,
    dir: impl AsFd,
    uid: u32,
) -> io::Result<()> {
    let request: Request = serde_json::from_slice(&read_frame(stream).await?).map_err(other)?;
    let head = match fs::statat(dir, ".head", AtFlags::SYMLINK_NOFOLLOW) {
        Ok(meta) => {
            if FileType::from_raw_mode(meta.st_mode) != FileType::RegularFile
                || meta.st_uid != uid
                || meta.st_mode & 0o7777 != 0o600
                || meta.st_nlink != 1
            {
                return Err(denied());
            }
            Some(
                String::from_utf8(root.read_file(".head", MAX_FRAME as u64).map_err(other)?)
                    .map_err(other)?,
            )
        }
        Err(error) if error == rustix::io::Errno::NOENT => None,
        Err(error) => return Err(other(error)),
    };
    let response = match request {
        Request::ReadHead { schema: 1 } => Response { ok: true, head },
        Request::CompareAndSetHead {
            schema: 1,
            expected,
            next,
        } => {
            if next.is_empty() || next.len() > MAX_FRAME / 2 {
                return Err(denied());
            }
            if expected == head {
                root.write_atomic(".head", next.as_bytes(), 0o600)
                    .map_err(other)?;
                Response {
                    ok: true,
                    head: Some(next),
                }
            } else {
                Response { ok: false, head }
            }
        }
        _ => return Err(denied()),
    };
    write_frame(stream, &serde_json::to_vec(&response).map_err(other)?).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    struct FakePeer(u32);
    impl PeerUid for FakePeer {
        fn peer_uid(&self, _: &UnixStream) -> io::Result<u32> {
            Ok(self.0)
        }
    }

    #[tokio::test]
    async fn injected_peers_must_match_and_differ_from_broker() {
        let (stream, _) = UnixStream::pair().expect("pair");
        assert!(authorized_peer(&FakePeer(11), &stream, 10, 11).is_ok());
        assert!(authorized_peer(&FakePeer(10), &stream, 10, 10).is_err());
        assert!(authorized_peer(&FakePeer(12), &stream, 10, 11).is_err());
    }

    async fn exchange(root: &Root, path: &Path, request: Request) -> Response {
        let (mut client, mut server) = UnixStream::pair().expect("pair");
        let client_future = async {
            let bytes = serde_json::to_vec(&request).expect("serialize");
            write_frame(&mut client, &bytes).await.expect("write");
            serde_json::from_slice(&read_frame(&mut client).await.expect("read")).expect("response")
        };
        let dir = fs::open(
            path,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .expect("open state");
        let server_future = handle(&mut server, root, &dir, rustix::process::geteuid().as_raw());
        let (response, served) = tokio::join!(client_future, server_future);
        served.expect("serve");
        response
    }

    #[tokio::test]
    async fn cas_rejects_stale_expected_head_and_persists() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = Root::open(
            &temp.path().canonicalize().expect("canonical path"),
            true,
            None,
        )
        .expect("root");
        let first = exchange(&root, temp.path(), Request::ReadHead { schema: 1 }).await;
        assert_eq!(first.head, None);
        let set = exchange(
            &root,
            temp.path(),
            Request::CompareAndSetHead {
                schema: 1,
                expected: None,
                next: "head-a".into(),
            },
        )
        .await;
        assert!(set.ok);
        let stale = exchange(
            &root,
            temp.path(),
            Request::CompareAndSetHead {
                schema: 1,
                expected: None,
                next: "head-b".into(),
            },
        )
        .await;
        assert!(!stale.ok);
        assert_eq!(stale.head.as_deref(), Some("head-a"));
        let read = exchange(&root, temp.path(), Request::ReadHead { schema: 1 }).await;
        assert_eq!(read.head.as_deref(), Some("head-a"));
    }

    #[tokio::test]
    async fn head_lookup_stays_anchored_after_parent_replacement() {
        let temp = tempfile::tempdir().expect("tempdir");
        let parent = temp.path().join("state");
        let moved = temp.path().join("moved");
        std::fs::create_dir(&parent).expect("state");
        std::fs::write(parent.join(".head"), "trusted").expect("head");
        std::fs::set_permissions(parent.join(".head"), std::fs::Permissions::from_mode(0o600))
            .expect("mode");
        let canonical = parent.canonicalize().expect("canonical");
        let root = Root::open(&canonical, true, None).expect("root");
        let fd = fs::open(
            &parent,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .expect("open");
        std::fs::rename(&parent, &moved).expect("rename");
        std::fs::create_dir(&parent).expect("replacement");
        std::fs::write(parent.join(".head"), "untrusted").expect("replacement head");
        let (mut client, mut server) = UnixStream::pair().expect("pair");
        let request = serde_json::to_vec(&Request::ReadHead { schema: 1 }).expect("serialize");
        let client_future = async {
            write_frame(&mut client, &request).await.expect("write");
            serde_json::from_slice::<Response>(&read_frame(&mut client).await.expect("read"))
                .expect("response")
        };
        let server_future = handle(&mut server, &root, &fd, rustix::process::geteuid().as_raw());
        let (response, served) = tokio::join!(client_future, server_future);
        served.expect("serve");
        assert_eq!(response.head.as_deref(), Some("trusted"));
    }

    #[test]
    fn socket_mode_uses_held_parent_after_rename() {
        let temp = tempfile::tempdir().expect("tempdir");
        let parent = temp.path().join("parent");
        let moved = temp.path().join("moved");
        let attacker = temp.path().join("attacker");
        std::fs::create_dir(&parent).expect("parent");
        std::fs::create_dir(&attacker).expect("attacker");
        let victim = attacker.join("sock");
        std::fs::write(&victim, b"data").expect("victim");
        std::fs::set_permissions(&victim, std::fs::Permissions::from_mode(0o600)).expect("mode");
        let socket = std::os::unix::net::UnixListener::bind(parent.join("sock")).expect("bind");
        let dir = fs::open(
            &parent,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .expect("open");
        std::fs::rename(&parent, &moved).expect("rename");
        symlink(&attacker, &parent).expect("replace");
        set_socket_mode(
            &dir,
            std::ffi::OsStr::new("sock"),
            rustix::process::geteuid().as_raw(),
            fs::fstat(&dir).expect("directory stat").st_gid,
        )
        .expect("socket chmod");
        assert_eq!(
            std::fs::metadata(&victim).expect("victim stat").mode() & 0o777,
            0o600
        );
        assert_eq!(
            std::fs::metadata(moved.join("sock"))
                .expect("socket stat")
                .mode()
                & 0o777,
            0o660
        );
        drop(socket);
    }

    #[test]
    fn socket_mode_rejects_wrong_group() {
        let temp = tempfile::tempdir().expect("tempdir");
        let socket =
            std::os::unix::net::UnixListener::bind(temp.path().join("sock")).expect("bind");
        let dir = fs::open(
            temp.path(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .expect("open");
        let stat = fs::statat(&dir, "sock", AtFlags::SYMLINK_NOFOLLOW).expect("stat");
        let incorrect_gid = stat.st_gid ^ 1;
        let mode_before = stat.st_mode;
        assert!(
            set_socket_mode(
                &dir,
                std::ffi::OsStr::new("sock"),
                rustix::process::geteuid().as_raw(),
                incorrect_gid
            )
            .is_err()
        );
        assert_eq!(
            fs::statat(&dir, "sock", AtFlags::SYMLINK_NOFOLLOW)
                .expect("stat")
                .st_mode,
            mode_before
        );
        drop(socket);
    }

    #[test]
    fn socket_mode_rejects_symlink_without_changing_target() {
        let temp = tempfile::tempdir().expect("tempdir");
        let target = temp.path().join("target");
        std::fs::write(&target, b"data").expect("target");
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).expect("mode");
        symlink(&target, temp.path().join("sock")).expect("symlink");
        let dir = fs::open(
            temp.path(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .expect("open");
        assert!(
            set_socket_mode(
                &dir,
                std::ffi::OsStr::new("sock"),
                rustix::process::geteuid().as_raw(),
                fs::fstat(&dir).expect("directory stat").st_gid
            )
            .is_err()
        );
        assert_eq!(
            std::fs::metadata(target).expect("stat").mode() & 0o777,
            0o600
        );
    }

    #[tokio::test]
    async fn rejects_invalid_permissions_and_socket_placement() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        let sockets = temp.path().join("sockets");
        std::fs::create_dir(&state).expect("state");
        std::fs::create_dir(&sockets).expect("sockets");
        std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).expect("mode");
        std::fs::set_permissions(&sockets, std::fs::Permissions::from_mode(0o750)).expect("mode");
        let uid = rustix::process::geteuid().as_raw();
        let mut config = Config {
            state_dir: state.clone(),
            socket: sockets.join("sock"),
            writer_uid: uid,
        };
        assert!(serve(&config).await.is_err());
        config.writer_uid = uid.wrapping_add(1);
        for mode in [0o755, 0o770] {
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(mode)).expect("mode");
            assert!(serve(&config).await.is_err());
        }
        std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o700)).expect("mode");
        for mode in [0o755, 0o770] {
            std::fs::set_permissions(&sockets, std::fs::Permissions::from_mode(mode))
                .expect("mode");
            assert!(serve(&config).await.is_err());
        }
        std::fs::set_permissions(&sockets, std::fs::Permissions::from_mode(0o750)).expect("mode");
        let socket_link = temp.path().join("socket-link");
        symlink(&sockets, &socket_link).expect("socket link");
        config.socket = socket_link.join("sock");
        assert!(serve(&config).await.is_err());
        config.socket = state.join("sock");
        assert!(serve(&config).await.is_err());
        config.socket = sockets.join("sock");
        std::fs::write(&config.socket, "occupied").expect("existing path");
        assert!(serve(&config).await.is_err());
        let link = temp.path().join("link");
        symlink(&state, &link).expect("symlink");
        config.state_dir = link;
        assert!(serve(&config).await.is_err());
    }
}
