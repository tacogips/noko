//! Host-configured identity and authenticated local engine transport.
//!
//! Authentication of a stream is only an admission check. It does not establish
//! engine mutation settlement or prove persistence of the configured generation.
//! Path checks assume the configured owner is trusted; they are not race-free
//! against that owner. Docker API negotiation is performed by the read-only
//! engine transport; this authority alone does not authorize mutations.
use rustix::net::sockopt::socket_peercred;
use std::{
    io,
    os::unix::{
        fs::{FileTypeExt, MetadataExt},
        net::UnixStream,
    },
    path::{Component, PathBuf},
};

fn denied() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "invalid local engine authority",
    )
}

/// Durable generation supplied by trusted host configuration and rotated when the store changes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EngineGeneration(String);

impl EngineGeneration {
    pub fn new(value: impl Into<String>) -> io::Result<Self> {
        let value = value.into();
        if value.is_empty()
            || value.len() > 128
            || !value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
        {
            return Err(denied());
        }
        Ok(Self(value))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Immutable engine identifier; short identifiers and uppercase hex are rejected.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FullContainerId(String);

impl FullContainerId {
    pub fn new(value: impl Into<String>) -> io::Result<Self> {
        let value = value.into();
        if value.len() != 64
            || !value
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(denied());
        }
        Ok(Self(value))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Host-owned endpoint configuration. Never construct this from a workflow payload.
pub struct HostEngineConfig {
    socket: PathBuf,
    owner_uid: u32,
    peer_uid: u32,
    generation: EngineGeneration,
    podman_storage: Option<super::PodmanStorageAuthority>,
}

impl HostEngineConfig {
    pub fn new(
        socket: PathBuf,
        owner_uid: u32,
        peer_uid: u32,
        generation: EngineGeneration,
    ) -> io::Result<Self> {
        if !socket.is_absolute()
            || socket
                .components()
                .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return Err(denied());
        }
        Ok(Self {
            socket,
            owner_uid,
            peer_uid,
            generation,
            podman_storage: None,
        })
    }

    /// Bind an explicitly provisioned Podman store to this root-owned engine.
    pub fn with_podman_storage(
        mut self,
        storage: super::PodmanStorageAuthority,
    ) -> io::Result<Self> {
        if self.owner_uid != 0 || self.peer_uid != 0 || storage.generation() != &self.generation {
            return Err(denied());
        }
        self.podman_storage = Some(storage);
        Ok(self)
    }

    /// Return the configured storage authority, if explicitly supplied.
    pub fn podman_storage(&self) -> Option<&super::PodmanStorageAuthority> {
        self.podman_storage.as_ref()
    }

    /// Return the trusted host-assigned store generation.
    pub fn generation(&self) -> &EngineGeneration {
        &self.generation
    }

    /// Authenticate every connection independently, including recovery streams.
    pub fn connect(&self) -> io::Result<EngineSession> {
        let before = self.check_path()?;
        let stream = UnixStream::connect(&self.socket)?;
        authenticate_peer(&stream, self.peer_uid)?;
        if self.check_path()? != before {
            return Err(denied());
        }
        Ok(EngineSession {
            stream,
            generation: self.generation.clone(),
        })
    }

    /// Authenticate a nonblocking connection. A busy socket fails closed instead
    /// of allowing connect to outlive the execution deadline.
    pub(super) fn connect_interruptible(
        &self,
        control: &super::EngineIoControl,
    ) -> io::Result<EngineSession> {
        control.check()?;
        let before = self.check_path()?;
        let socket = rustix::net::socket_with(
            rustix::net::AddressFamily::UNIX,
            rustix::net::SocketType::STREAM,
            rustix::net::SocketFlags::CLOEXEC | rustix::net::SocketFlags::NONBLOCK,
            None,
        )?;
        let address = rustix::net::SocketAddrUnix::new(&self.socket)?;
        rustix::net::connect(&socket, &address)?;
        let stream = UnixStream::from(socket);
        stream.set_nonblocking(false)?;
        control.check()?;
        authenticate_peer(&stream, self.peer_uid)?;
        if self.check_path()? != before {
            return Err(denied());
        }
        control.check()?;
        Ok(EngineSession {
            stream,
            generation: self.generation.clone(),
        })
    }

    fn check_path(&self) -> io::Result<(u64, u64)> {
        let parent = self.socket.parent().ok_or_else(denied)?;
        for path in parent.ancestors() {
            let metadata = std::fs::symlink_metadata(path)?;
            if !metadata.is_dir()
                || (metadata.uid() != 0 && metadata.uid() != self.owner_uid)
                || metadata.mode() & 0o022 != 0
            {
                return Err(denied());
            }
        }
        let metadata = std::fs::symlink_metadata(&self.socket)?;
        if !metadata.file_type().is_socket()
            || metadata.uid() != self.owner_uid
            || metadata.mode() & 0o022 != 0
            || (self.podman_storage.is_some() && metadata.mode() & 0o7777 != 0o600)
        {
            return Err(denied());
        }
        Ok((metadata.dev(), metadata.ino()))
    }
}

fn authenticate_peer(stream: &UnixStream, expected_uid: u32) -> io::Result<()> {
    if socket_peercred(stream)?.uid.as_raw() != expected_uid {
        return Err(denied());
    }
    Ok(())
}

/// A connected stream authenticated against host configuration.
pub struct EngineSession {
    stream: UnixStream,
    generation: EngineGeneration,
}
impl EngineSession {
    pub fn generation(&self) -> &EngineGeneration {
        &self.generation
    }
    pub fn into_stream(self) -> UnixStream {
        self.stream
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identities_are_strict() {
        assert!(EngineGeneration::new("host-generation-1").is_ok());
        assert!(EngineGeneration::new("bad/path").is_err());
        assert!(FullContainerId::new("a".repeat(64)).is_ok());
        assert!(FullContainerId::new("A".repeat(64)).is_err());
        assert!(FullContainerId::new("a".repeat(63)).is_err());
    }

    #[test]
    fn rejects_wrong_peer() {
        let (stream, _peer) = UnixStream::pair().unwrap();
        let uid = rustix::process::getuid().as_raw();
        assert!(authenticate_peer(&stream, uid).is_ok());
        assert!(authenticate_peer(&stream, uid.wrapping_add(1)).is_err());
    }

    #[test]
    fn refuses_unprotected_directory_before_connecting() {
        let temp = tempfile::tempdir().unwrap();
        let socket = temp.path().join("engine.sock");
        let _listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let config = HostEngineConfig::new(
            socket,
            rustix::process::getuid().as_raw(),
            rustix::process::getuid().as_raw(),
            EngineGeneration::new("generation").unwrap(),
        )
        .unwrap();
        // Make the immediate parent explicitly untrusted, regardless of TMPDIR.
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(
            config.connect().err().unwrap().kind(),
            io::ErrorKind::PermissionDenied
        );
    }
}
