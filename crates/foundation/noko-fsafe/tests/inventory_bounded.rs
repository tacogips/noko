#![cfg(unix)]
use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};
use std::sync::Arc;

#[test]
fn inventory_bounded_counts_nested_entries_and_enforces_limit() {
    let temp = tempfile::tempdir().unwrap();
    std::fs::create_dir(temp.path().join("dir")).unwrap();
    std::fs::write(temp.path().join("dir/file"), b"synthetic").unwrap();
    let root = Root::open(temp.path(), false, None).unwrap();
    assert!(root.inventory_bounded(0).unwrap().is_none());
    assert!(root.inventory_bounded(1).unwrap().is_none());
    let entries = root.inventory_bounded(2).unwrap().unwrap();
    assert_eq!(entries.len(), 2);
    assert!(entries.iter().any(|entry| entry.path == "dir/file"));
}

#[test]
fn inventory_bounded_counts_skipped_entries() {
    struct Skip;
    impl FaultHooks for Skip {
        fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
            if point == FaultPoint::LeafFile {
                Err(FsafeError::IdentityChanged)
            } else {
                Ok(())
            }
        }
    }
    let temp = tempfile::tempdir().unwrap();
    std::fs::write(temp.path().join("file"), b"synthetic").unwrap();
    let root = Root::open(temp.path(), false, Some(Arc::new(Skip))).unwrap();
    assert!(root.inventory_bounded(0).unwrap().is_none());
    assert!(root.inventory_bounded(1).unwrap().unwrap().is_empty());
}
