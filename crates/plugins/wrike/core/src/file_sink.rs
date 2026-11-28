//! Exclusive file publication requires an atomic, identity-pinned fsafe primitive.
use noko_fsafe::FsafeError;
use std::path::Path;

/// Fail closed until exclusive publication can pin the source through rename.
pub fn write_exclusive(_destination: &Path, _data: &[u8]) -> Result<(), FsafeError> {
    Err(FsafeError::Unsupported)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unsupported_publication_does_not_create_destination() {
        let dir = tempfile::tempdir().unwrap();
        let destination = dir.path().join("download");
        assert!(write_exclusive(&destination, b"complete").is_err());
        assert!(!destination.exists());
    }
}
