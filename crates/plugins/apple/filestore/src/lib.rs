#![forbid(unsafe_code)]
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_apple_core::{AppleError, ErrorCode};
use ring::hmac;
use serde::{Deserialize, Serialize};
use std::path::Path;
use subtle::ConstantTimeEq;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DownloadKey {
    pub domain: String,
    pub item_id: String,
    pub filename: String,
    pub expires_at: i64,
}
pub trait KeyCodec: Send + Sync {
    fn sign(&self, key: &DownloadKey) -> Result<String, AppleError>;
    fn verify(&self, token: &str, now: i64) -> Result<DownloadKey, AppleError>;
}
pub struct HmacKeyCodec {
    key: hmac::Key,
}
impl HmacKeyCodec {
    pub fn new(secret: &[u8]) -> Result<Self, AppleError> {
        if secret.len() < 32 {
            return Err(invalid_key());
        }
        Ok(Self {
            key: hmac::Key::new(hmac::HMAC_SHA256, secret),
        })
    }
}
fn invalid_key() -> AppleError {
    AppleError::coded(ErrorCode::InvalidDownloadKey, "Invalid download key")
}
impl KeyCodec for HmacKeyCodec {
    fn sign(&self, key: &DownloadKey) -> Result<String, AppleError> {
        let data = serde_json::to_vec(key).map_err(|_| invalid_key())?;
        let tag = hmac::sign(&self.key, &data);
        Ok(format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(data),
            URL_SAFE_NO_PAD.encode(tag.as_ref())
        ))
    }
    fn verify(&self, token: &str, now: i64) -> Result<DownloadKey, AppleError> {
        let (data, tag) = token.split_once('.').ok_or_else(invalid_key)?;
        let data = URL_SAFE_NO_PAD.decode(data).map_err(|_| invalid_key())?;
        let tag = URL_SAFE_NO_PAD.decode(tag).map_err(|_| invalid_key())?;
        let expected = hmac::sign(&self.key, &data);
        if tag.len() != expected.as_ref().len()
            || !bool::from(tag.as_slice().ct_eq(expected.as_ref()))
        {
            return Err(invalid_key());
        }
        let key: DownloadKey = serde_json::from_slice(&data).map_err(|_| invalid_key())?;
        if key.expires_at <= now {
            return Err(invalid_key());
        }
        Ok(key)
    }
}
fn filesystem_path(path: &Path) -> std::path::PathBuf {
    #[cfg(target_os = "macos")]
    {
        if let Ok(tail) = path.strip_prefix("/var") {
            return Path::new("/private/var").join(tail);
        }
        if let Ok(tail) = path.strip_prefix("/tmp") {
            return Path::new("/private/tmp").join(tail);
        }
    }
    path.to_path_buf()
}

pub struct CacheStore {
    root: noko_fsafe::Root,
}
impl CacheStore {
    pub fn open(path: &Path) -> Result<Self, AppleError> {
        noko_fsafe::Root::open(&filesystem_path(path), true, None)
            .map(|root| Self { root })
            .map_err(|_| storage_error())
    }
    pub fn write(&self, name: &str, bytes: &[u8]) -> Result<(), AppleError> {
        self.root
            .write_atomic(name, bytes, 0o600)
            .map_err(|_| storage_error())
    }
    /// Remove all managed cache entries without following links.
    pub fn prune(&self) -> Result<(), AppleError> {
        self.root
            .remove_tree_contents()
            .map_err(|_| storage_error())
    }
    pub fn read(&self, name: &str, max_bytes: u64) -> Result<Vec<u8>, AppleError> {
        self.root
            .read_file(name, max_bytes)
            .map_err(|_| storage_error())
    }
}
/// Copy a database and its SQLite sidecars into a private snapshot directory.
pub fn snapshot_sqlite_db(
    source: &Path,
    cache_root: &Path,
    label: &str,
) -> Result<std::path::PathBuf, AppleError> {
    use std::os::unix::fs::DirBuilderExt;
    if !noko_fsafe::valid_component(label.as_bytes()) {
        return Err(storage_error());
    }
    let parent = source.parent().ok_or_else(storage_error)?;
    let name = source
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(storage_error)?;
    if !noko_fsafe::valid_component(name.as_bytes()) {
        return Err(storage_error());
    }
    let input = noko_fsafe::Root::open(&filesystem_path(parent), true, None)
        .map_err(|_| storage_error())?;
    let cache = noko_fsafe::Root::open(&filesystem_path(cache_root), true, None)
        .map_err(|_| storage_error())?;
    let cache_path = cache.stable_path().map_err(|_| storage_error())?;
    let directory = cache_path.join(format!("{}-{}", label, uuid::Uuid::new_v4()));
    std::fs::DirBuilder::new()
        .mode(0o700)
        .create(&directory)
        .map_err(|_| storage_error())?;
    let output = noko_fsafe::Root::open(&directory, true, None).map_err(|_| storage_error())?;
    for suffix in ["", "-wal", "-shm"] {
        let file = format!("{name}{suffix}");
        if !suffix.is_empty() {
            match std::fs::symlink_metadata(parent.join(&file)) {
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
                Err(_) => return Err(storage_error()),
                Ok(metadata) if !metadata.file_type().is_file() => return Err(storage_error()),
                Ok(_) => {}
            }
        }
        let bytes = input
            .read_file(&file, 1_073_741_824)
            .map_err(|_| storage_error())?;
        output
            .write_atomic(&file, &bytes, 0o600)
            .map_err(|_| storage_error())?;
    }
    Ok(directory.join(name))
}

fn storage_error() -> AppleError {
    AppleError::coded(ErrorCode::StorageError, "Storage operation failed")
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cache_rejects_traversal_and_snapshot_copies_sidecars() {
        let root = tempfile::tempdir().unwrap();
        let store = CacheStore::open(root.path()).unwrap();
        assert!(store.write("../escape", b"x").is_err());
        std::os::unix::fs::symlink(root.path(), root.path().join("link")).unwrap();
        assert!(store.read("link", 100).is_err());
        std::fs::remove_file(root.path().join("link")).unwrap();
        let input = tempfile::tempdir().unwrap();
        std::fs::write(input.path().join("db"), b"database").unwrap();
        std::fs::write(input.path().join("db-wal"), b"wal").unwrap();
        let snapshot = snapshot_sqlite_db(&input.path().join("db"), root.path(), "copy").unwrap();
        assert_eq!(std::fs::read(&snapshot).unwrap(), b"database");
        assert_eq!(
            std::fs::read(snapshot.with_file_name("db-wal")).unwrap(),
            b"wal"
        );
        store.prune().unwrap();
        assert!(!snapshot.exists());
    }

    #[test]
    fn signed_key_checks_integrity_and_expiry() {
        assert!(HmacKeyCodec::new(b"short").is_err());
        let codec = HmacKeyCodec::new(b"01234567890123456789012345678901").unwrap();
        let key = DownloadKey {
            domain: "mail".into(),
            item_id: "1".into(),
            filename: "a".into(),
            expires_at: 10,
        };
        let token = codec.sign(&key).unwrap();
        assert_eq!(codec.verify(&token, 9).unwrap(), key);
        assert!(codec.verify(&token, 10).is_err());
        assert!(codec.verify(&(token + "x"), 9).is_err());
    }
}

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;
