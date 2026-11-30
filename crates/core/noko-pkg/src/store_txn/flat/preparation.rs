//! Pre-publication checks for a complete preparation candidate.

use super::{BoundTarget, Record, TransactionError, missing};
use crate::pkgtxn::ArtifactBinding;
use noko_fsafe::{Identity, Root};

impl From<Identity> for ArtifactBinding {
    fn from(identity: Identity) -> Self {
        Self {
            device: identity.dev,
            inode: identity.ino,
        }
    }
}

fn require_absent(parent: &Root, leaf: &str) -> Result<(), TransactionError> {
    match parent.stat_at(leaf) {
        Err(error) if missing(&error) => Ok(()),
        Err(error) => Err(error.into()),
        Ok(_) => Err(TransactionError::Unsafe),
    }
}

/// No target has been moved when the initial journal is still a candidate.
pub(super) fn require_unmoved_targets(targets: &[BoundTarget]) -> Result<(), TransactionError> {
    for target in targets {
        let layout = &target.layout;
        layout.require_current_parent()?;
        require_absent(&layout.parent, &layout.backup)?;
        require_absent(&layout.parent, &layout.discard)?;
        layout.require_current_parent()?;
    }
    Ok(())
}

/// Before retirement starts, only the original writer's stage may be present.
pub(super) fn require_stage(
    record: &Record,
    index: usize,
    observed: Option<Identity>,
) -> Result<(), TransactionError> {
    if let Some(ownership) = record
        .flat_authority
        .as_ref()
        .and_then(|flat| flat.preparation.as_ref())
        .filter(|_| record.target_retirement.is_none())
        && ownership.stages.get(index).copied() != Some(observed.map(ArtifactBinding::from))
    {
        return Err(TransactionError::Unsafe);
    }
    Ok(())
}

/// After the retirement checkpoint, lock scratch may already have been removed.
pub(super) fn require_locks(
    record: &Record,
    actual: [Option<Identity>; 2],
) -> Result<(), TransactionError> {
    if let Some(ownership) = record
        .flat_authority
        .as_ref()
        .and_then(|flat| flat.preparation.as_ref())
    {
        let expected = [Some(ownership.staged_lock), ownership.backup_lock];
        if actual.into_iter().zip(expected).any(|(actual, expected)| {
            (actual.is_some() || record.target_retirement.is_none())
                && actual.map(ArtifactBinding::from) != expected
        }) {
            return Err(TransactionError::Unsafe);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unexplained_entries_are_rejected_without_mutation() {
        let temporary = tempfile::tempdir().unwrap();
        let path = temporary.path().canonicalize().unwrap();
        let root = Root::open(&path, true, None).unwrap();
        for leaf in ["backup", "discard"] {
            assert!(require_absent(&root, leaf).is_ok());
            root.write_atomic(leaf, b"foreign", 0o600).unwrap();
            assert!(require_absent(&root, leaf).is_err());
            assert_eq!(
                std::fs::read(temporary.path().join(leaf)).unwrap(),
                b"foreign"
            );
        }
    }
}
