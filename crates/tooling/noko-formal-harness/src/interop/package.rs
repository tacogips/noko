//! Replay and verify captured package locks and installed trees.
use noko_pkg::{integrity::inspect_package, lockfile::LockFile};
use std::path::Path;

/// Decode the legacy lockfile and verify a package's independently pinned digest.
pub fn verify_package(lock_bytes: &[u8], name: &str, path: &Path) -> Result<(), String> {
    let lock = LockFile::decode(lock_bytes).map_err(|e| e.to_string())?;
    let entry = lock
        .packages
        .get(name)
        .ok_or_else(|| format!("missing package: {name}"))?;
    let package = inspect_package(path).map_err(|e| e.to_string())?;
    entry
        .verify_digest(package.digest())
        .map_err(|e| e.to_string())
}
