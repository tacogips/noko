use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};

use super::{FileContents, PublishError};
use crate::publish::local::replace;

/// Restore an admitted file preimage through a pinned parent. For a newly
/// created projection, move it off the public name before checking ownership
/// again, so a later regular substitution cannot be mistaken for the postimage.
pub(in crate::publish) fn restore(
    parent: &Root,
    leaf: &str,
    identity: Identity,
    after: &FileContents,
    before: Option<&FileContents>,
) -> Result<(), PublishError> {
    let stat = parent.stat_at(leaf)?;
    if stat.info.identity != identity {
        return Err(FsafeError::IdentityChanged.into());
    }
    if let Some((bytes, mode)) = before {
        replace::publish_file(parent, leaf, Some(stat), Some(after), bytes, *mode)?;
        return Ok(());
    }

    require_owned(parent, leaf, stat, after)?;
    let discard = format!(".noko-projection-rollback-{}", uuid::Uuid::new_v4());
    parent.rename_exclusive(leaf, &discard)?;
    if let Err(error) = require_owned(parent, &discard, stat, after) {
        // Preserve a raced occupant, even when another entry has filled its old name.
        parent.rename_exclusive(&discard, leaf)?;
        return Err(error);
    }
    parent.sync_dir(SyncMode::FullBarrier)?;
    require_owned(parent, &discard, stat, after)?;
    parent.unlink_at(&discard)?;
    parent.sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

fn require_owned(
    parent: &Root,
    leaf: &str,
    stat: StatInfo,
    after: &FileContents,
) -> Result<(), PublishError> {
    let (bytes, mode) = after;
    if stat.info.kind != FileKind::Regular
        || stat.info.nlink != 1
        || stat.info.mode & 0o777 != *mode
        || stat.info.size != bytes.len() as u64
        || parent.stat_at(leaf)? != stat
        || !parent.names_at("")?.iter().any(|name| name == leaf)
        || parent.read_file(leaf, bytes.len() as u64)? != *bytes
        || parent.stat_at(leaf)? != stat
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    Ok(())
}
