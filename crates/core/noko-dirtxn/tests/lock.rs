use noko_dirtxn::dirtxn::{TargetLock, TargetLockError};

#[test]
fn lock_excludes_contenders_and_can_be_reacquired() {
    let temp = tempfile::tempdir().unwrap();
    let first = TargetLock::acquire(temp.path(), temp.path(), "first").unwrap();
    assert!(matches!(
        TargetLock::acquire(temp.path(), temp.path(), "second"),
        Err(TargetLockError::TargetLocked)
    ));
    drop(first);
    TargetLock::acquire(temp.path(), temp.path(), "second").unwrap();
}
