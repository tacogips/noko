#![forbid(unsafe_code)]
//! Generation naming, allocation, and durability.

use crate::error::{Result, SearchError};
use noko_fsafe::{Root, SyncMode};

const ENROLLMENT_LOSS_MARKER: &str = "enrollment-unverified";

pub(crate) fn enrollment_loss_marker_exists(path: &std::path::Path) -> Result<bool> {
    Ok(path.join(ENROLLMENT_LOSS_MARKER).try_exists()?)
}
pub(crate) fn mark_enrollment_loss(root: &Root) -> Result<()> {
    root.write_atomic(ENROLLMENT_LOSS_MARKER, b"unverified\n", 0o600)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}
pub(crate) fn clear_enrollment_loss(root: &Root, path: &std::path::Path) -> Result<()> {
    if enrollment_loss_marker_exists(path)? {
        root.remove_file(ENROLLMENT_LOSS_MARKER)?;
        root.sync_dir(SyncMode::StandardFsync)?;
    }
    Ok(())
}

pub(crate) fn validate_gen_dir_name(name: &str) -> Result<()> {
    let rest = name
        .strip_prefix("gen-")
        .ok_or(SearchError::Invalid("invalid generation directory"))?;
    let mut parts = rest.split('-');
    let number = parts.next().unwrap_or_default();
    let nonce = parts.next();
    let valid_nonce = nonce.is_none_or(|value| {
        !value.is_empty()
            && value
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    });
    if number.is_empty()
        || !number.bytes().all(|byte| byte.is_ascii_digit())
        || !valid_nonce
        || parts.next().is_some()
    {
        return Err(SearchError::Invalid("invalid generation directory"));
    }
    Ok(())
}

pub(crate) fn allocate_generation_dir(root: &Root, next_gen: u64) -> Result<String> {
    let dir = format!("gen-{next_gen}-{}", uuid::Uuid::new_v4().simple());
    root.mkdir_at(&dir, 0o700)?;
    let child = root.open_dir(&dir)?;
    let _ = child.open_lock_file("reader.lock", 0o600)?;
    Ok(dir)
}

pub(crate) fn sync_generation_and_parent(root: &Root, dir_name: &str) -> Result<()> {
    validate_gen_dir_name(dir_name)?;
    root.sync_tree(dir_name, SyncMode::StandardFsync)?;
    root.sync_dir(SyncMode::StandardFsync)?;
    Ok(())
}

pub(crate) fn cleanup_retired_generations(
    root: &Root,
    _path: &std::path::Path,
    active_dir: &str,
    in_progress_dir: Option<&str>,
    remove_legacy_flat: bool,
) -> Result<()> {
    for name in root.names_at("")? {
        if name.starts_with("gen-") {
            validate_gen_dir_name(&name)?;
            if name == active_dir || in_progress_dir == Some(name.as_str()) {
                continue;
            }
            let child = root.open_dir(&name)?;
            let (lock, _) = child.open_lock_file("reader.lock", 0o600)?;
            match lock.try_lock() {
                Ok(()) => {}
                Err(std::fs::TryLockError::WouldBlock) => continue,
                Err(std::fs::TryLockError::Error(error)) => return Err(error.into()),
            }
            let identity = child.identity();
            child.remove_tree_contents()?;
            root.remove_private_empty_dir_at(&name, identity)?;
        } else if remove_legacy_flat && is_legacy_index_file(&name) {
            let info = root.stat_at(&name)?.info;
            if info.kind == noko_fsafe::FileKind::Regular {
                root.remove_file(&name)?;
            }
        }
    }
    Ok(())
}

fn is_legacy_index_file(name: &str) -> bool {
    if matches!(
        name,
        "meta.json" | ".managed.json" | ".tantivy-writer.lock" | ".tantivy-meta.lock"
    ) {
        return true;
    }
    let Some((stem, extension)) = name.split_once('.') else {
        return false;
    };
    if uuid::Uuid::parse_str(stem).is_err() {
        return false;
    }
    matches!(
        extension,
        "idx" | "pos" | "term" | "store" | "store.temp" | "fast" | "fieldnorm"
    ) || extension
        .strip_suffix(".del")
        .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_generation_names() {
        for valid in ["gen-0", "gen-42-123abc"] {
            assert!(validate_gen_dir_name(valid).is_ok(), "{valid}");
        }
        for invalid in [
            "gen-",
            "gen--a",
            "gen-1-",
            "gen-1-AB",
            "gen-1-ab/c",
            "gen-1-ab-c",
        ] {
            assert!(validate_gen_dir_name(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn allocates_and_syncs_private_generation() {
        let temp = tempfile::tempdir().unwrap();
        let root = Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let name = allocate_generation_dir(&root, 7).unwrap();
        assert!(name.starts_with("gen-7-"));
        assert!(temp.path().join(&name).join("reader.lock").is_file());
        sync_generation_and_parent(&root, &name).unwrap();
    }
    #[test]
    fn cleanup_preserves_pinned_generation() {
        let temp = tempfile::tempdir().unwrap();
        let root = Root::open(&temp.path().canonicalize().unwrap(), true, None).unwrap();
        let retired = allocate_generation_dir(&root, 1).unwrap();
        let active = allocate_generation_dir(&root, 2).unwrap();
        let child = root.open_dir(&retired).unwrap();
        let (reader, _) = child.open_lock_file("reader.lock", 0o600).unwrap();
        reader.lock_shared().unwrap();
        cleanup_retired_generations(&root, temp.path(), &active, None, false).unwrap();
        assert!(temp.path().join(&retired).exists());
        reader.unlock().unwrap();
        cleanup_retired_generations(&root, temp.path(), &active, None, false).unwrap();
        assert!(!temp.path().join(&retired).exists());
        assert!(temp.path().join(&active).exists());
    }
}
