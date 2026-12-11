//! Pinned private token-file storage.
use std::path::{Path, PathBuf};

/// Token file rooted in an explicitly selected private directory.
pub struct TokenStore {
    directory: PathBuf,
}

impl TokenStore {
    /// Construct a store without reading process environment.
    #[must_use]
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self {
            directory: directory.into(),
        }
    }

    /// Select the path of the token file.
    #[must_use]
    pub fn path(&self) -> PathBuf {
        self.directory.join("tokens.json")
    }

    /// Read a strictly owned private regular file with exactly one link.
    pub fn read(&self) -> Result<Vec<u8>, noko_fsafe::FsafeError> {
        noko_fsafe::read_private(
            &self.path(),
            1024 * 1024,
            &noko_fsafe::OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )
    }

    /// Remove saved credentials after validating the private file.
    pub fn remove(&self) -> Result<(), String> {
        self.read()
            .map_err(|_| "unable to read saved credentials".to_owned())?;
        let root = noko_fsafe::Root::open(&self.directory, true, None)
            .map_err(|_| "unable to open credential directory".to_owned())?;
        root.remove_file("tokens.json")
            .map_err(|_| "unable to remove saved credentials".to_owned())
    }

    /// Create a private directory and atomically write its token file.
    pub fn write(&self, bytes: &[u8]) -> Result<(), noko_fsafe::FsafeError> {
        noko_fsafe::ensure_private_dir(
            &self.directory,
            &noko_fsafe::PrivateDirOptions::platform_defaults(),
        )?;
        noko_fsafe::write_private(&self.path(), bytes)
    }
}

/// Select the configured authentication directory in precedence order.
#[must_use]
pub fn auth_directory<'a>(
    noko: Option<&'a Path>,
    legacy: Option<&'a Path>,
    home: &'a Path,
) -> PathBuf {
    noko.or(legacy)
        .map_or_else(|| home.join(".config/youtube-gateway"), Path::to_path_buf)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn private_store_round_trip_and_hard_link_rejection() {
        let temp = tempfile::tempdir().unwrap();
        let directory = std::fs::canonicalize(temp.path()).unwrap();
        let store = TokenStore::new(directory.join("auth"));
        store.write(br#"{"access_token":"secret"}"#).unwrap();
        assert_eq!(store.read().unwrap(), br#"{"access_token":"secret"}"#);
        std::fs::hard_link(store.path(), temp.path().join("linked")).unwrap();
        assert!(store.read().is_err());
    }
}
