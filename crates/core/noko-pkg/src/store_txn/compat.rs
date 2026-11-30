use super::*;
use crate::pkgtxn::LockSelector;
use noko_fsafe::Root;

type Observer<'a> = dyn FnMut(&Root, &str) -> Result<Option<String>, TransactionError> + 'a;

macro_rules! observation_wrapper {
    ($name:ident, $inner:ident, $record:ty, $result:ty) => {
        pub(crate) fn $name(
            guard: &StoreGuard,
            scope: &Root,
            record: $record,
            authorized: &HashSet<String>,
            mut observe: impl FnMut(&Root, &str) -> Result<Option<String>, TransactionError>,
        ) -> Result<$result, TransactionError> {
            let roots = TransactionRoots::new(scope, scope, LockSelector::Canonical);
            let observer: &mut Observer<'_> = &mut observe;
            $inner(guard, &roots, record, authorized, observer)
        }
    };
}
observation_wrapper!(
    classify_recovery,
    classify_recovery_with_roots,
    &Record,
    crate::pkgtxn_recover::Recovery
);
observation_wrapper!(apply_targets, apply_targets_with_roots, &mut Record, ());
observation_wrapper!(commit_targets, commit_targets_with_roots, &mut Record, ());
observation_wrapper!(rollback_targets, rollback_targets_with_roots, &Record, ());
observation_wrapper!(retire, retire_with_roots, &Record, ());

pub(crate) fn recover(
    guard: &StoreGuard,
    scope: &Root,
    authorized: &HashSet<String>,
) -> Result<(), TransactionError> {
    recover_with_roots(
        guard,
        &TransactionRoots::new(scope, scope, LockSelector::Canonical),
        authorized,
    )
}
pub(crate) fn execute(
    guard: &StoreGuard,
    scope: &Root,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
) -> Result<(), TransactionError> {
    let roots = TransactionRoots::new(scope, scope, LockSelector::Canonical);
    if record.lock_authority.is_none() {
        record.lock_authority = Some(roots.authority()?);
    }
    execute_with_roots(guard, &roots, record, authorized, new_lock)
}
pub(crate) fn execute_batch(
    guard: &StoreGuard,
    scope: &Root,
    batch: &crate::package_store::StagedBatch,
    authorized: &HashSet<String>,
    new_lock: &[u8],
) -> Result<(), TransactionError> {
    execute_batch_with_roots(
        guard,
        &TransactionRoots::new(scope, scope, LockSelector::Canonical),
        batch,
        authorized,
        new_lock,
    )
}
