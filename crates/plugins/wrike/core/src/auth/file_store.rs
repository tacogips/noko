//! Descriptor-checked private storage for a host and client identity.
use std::path::{Path, PathBuf};

use crate::{Secret, ValidationError};

const MAX_TOKEN_BYTES: u64 = 1024 * 1024;

/// Stores an opaque OAuth token record under a fingerprint of its origin and client.
pub struct FileTokenStore {
    directory: PathBuf,
    filename: String,
}

impl FileTokenStore {
    /// Create a store for an allowlisted HTTPS Wrike origin and OAuth client.
    pub fn new(
        directory: impl Into<PathBuf>,
        origin: &url::Url,
        client_id: &str,
    ) -> Result<Self, ValidationError> {
        let host = origin.host_str().ok_or(ValidationError)?;
        if !super::valid_base_url(origin) || client_id.is_empty() {
            return Err(ValidationError);
        }
        let mut context = ring::digest::Context::new(&ring::digest::SHA256);
        context.update(host.as_bytes());
        if origin.scheme() != "https" {
            context.update(b"\0http");
        }
        if let Some(port) = origin.port() {
            context.update(&port.to_be_bytes());
        }
        context.update(&[0]);
        context.update(client_id.as_bytes());
        let digest = context.finish();
        let mut fingerprint = String::with_capacity(64);
        for byte in digest.as_ref() {
            use std::fmt::Write;
            write!(&mut fingerprint, "{byte:02x}").map_err(|_| ValidationError)?;
        }
        Ok(Self {
            directory: directory.into(),
            filename: format!("wrike-{fingerprint}.json"),
        })
    }

    /// Return the path used for the private token record.
    pub fn path(&self) -> PathBuf {
        self.directory.join(&self.filename)
    }

    /// Atomically save a bounded record with private permissions.
    pub fn save(&self, record: &Secret) -> Result<(), noko_fsafe::FsafeError> {
        if record.expose().len() as u64 > MAX_TOKEN_BYTES {
            return Err(noko_fsafe::FsafeError::TooLarge);
        }
        noko_fsafe::ensure_private_dir(
            &self.directory,
            &noko_fsafe::PrivateDirOptions::platform_defaults(),
        )?;
        noko_fsafe::write_private(&self.path(), record.expose().as_bytes())
    }

    /// Load the record after owner, permissions, size, and link-count checks.
    pub fn load(&self) -> Result<Secret, noko_fsafe::FsafeError> {
        let bytes = noko_fsafe::read_private(
            &self.path(),
            MAX_TOKEN_BYTES,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )?;
        String::from_utf8(bytes)
            .map(Secret::new)
            .map_err(|_| noko_fsafe::FsafeError::InvalidPath)
    }

    /// Check whether a readable, valid private record exists.
    pub fn status(&self) -> Result<bool, noko_fsafe::FsafeError> {
        match self.load() {
            Ok(_) => Ok(true),
            Err(noko_fsafe::FsafeError::Io { source, .. })
                if source.kind() == std::io::ErrorKind::NotFound =>
            {
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }

    /// Remove an existing private record from the pinned directory.
    pub fn logout(&self) -> Result<(), noko_fsafe::FsafeError> {
        self.load()?;
        let root = noko_fsafe::Root::open(Path::new(&self.directory), true, None)?;
        root.remove_file(&self.filename)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn private_store_round_trip_and_host_isolation() {
        let temp = tempfile::tempdir().unwrap();
        let dir = std::fs::canonicalize(temp.path()).unwrap().join("tokens");
        let first = FileTokenStore::new(
            &dir,
            &url::Url::parse("https://www.wrike.com/api/v4").unwrap(),
            "client",
        )
        .unwrap();
        let second = FileTokenStore::new(
            &dir,
            &url::Url::parse("https://app-eu.wrike.com/api/v4").unwrap(),
            "client",
        )
        .unwrap();
        assert_ne!(first.path(), second.path());
        assert!(!first.status().unwrap());
        first.save(&Secret::new("synthetic-token".into())).unwrap();
        assert_eq!(first.load().unwrap().expose(), "synthetic-token");
        assert!(first.status().unwrap());
        assert!(!second.status().unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(first.path())
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
        }
        first.logout().unwrap();
        assert!(!first.status().unwrap());
    }

    #[test]
    fn rejects_non_wrike_origin() {
        assert!(
            FileTokenStore::new(
                ".",
                &url::Url::parse("https://example.com").unwrap(),
                "client"
            )
            .is_err()
        );
    }
}
