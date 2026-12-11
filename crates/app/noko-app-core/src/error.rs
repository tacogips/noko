//! Errors for host filesystem operations.
#[derive(Debug, thiserror::Error)]
pub enum HostPathError {
    #[error("Unix socket path exceeds platform limit")]
    SocketPathTooLong,
    #[error(transparent)]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error(transparent)]
    Toml(#[from] toml::de::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
