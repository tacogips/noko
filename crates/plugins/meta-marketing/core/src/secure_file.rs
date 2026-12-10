//! Bounded private file storage.
use noko_fsafe::{
    FsafeError, OwnerCheck, PrivateDirOptions, ensure_private_dir, read_private, write_private,
};
use std::path::{Path, PathBuf};

/// A private, bounded local file using no-follow reads and atomic replacement.
pub struct SecureLocalFile(PathBuf);
impl SecureLocalFile {
    pub const MAX_BYTES: usize = 1024 * 1024;
    #[must_use]
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self(path.into())
    }
    /// Read a regular, singly linked, owner-only file.
    pub fn read(&self) -> Result<Vec<u8>, FsafeError> {
        read_private(
            &self.0,
            Self::MAX_BYTES as u64,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )
    }
    /// Replace a file atomically beneath an owner-only directory and sync its parent.
    pub fn replace(&self, data: &[u8]) -> Result<(), FsafeError> {
        if data.len() > Self::MAX_BYTES {
            return Err(FsafeError::TooLarge);
        }
        let parent = self
            .0
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        ensure_private_dir(parent, &PrivateDirOptions::platform_defaults())?;
        match self.read() {
            Ok(_) => (),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            }
            Err(error) => return Err(error),
        }
        write_private(&self.0, data)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn private_file_roundtrip_and_limits() {
        let dir = tempfile::tempdir().expect("directory");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
                .expect("mode");
        }
        let path = dir.path().canonicalize().expect("canonical").join("secret");
        let file = SecureLocalFile::new(path);
        file.replace(b"first").expect("write");
        file.replace(b"second").expect("replace");
        assert_eq!(file.read().expect("read"), b"second");
        assert!(matches!(
            file.replace(&vec![0; SecureLocalFile::MAX_BYTES + 1]),
            Err(FsafeError::TooLarge)
        ));
    }
    #[cfg(unix)]
    #[test]
    fn symlink_file_is_rejected() {
        let dir = tempfile::tempdir().expect("directory");
        let base = dir.path().canonicalize().expect("canonical");
        std::os::unix::fs::symlink("missing", base.join("link")).expect("link");
        let file = SecureLocalFile::new(base.join("link"));
        assert!(file.read().is_err());
        assert!(file.replace(b"x").is_err());
    }
}
