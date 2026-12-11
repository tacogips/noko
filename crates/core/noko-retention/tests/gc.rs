#![cfg(unix)]
use noko_fsafe::Root;
use noko_retention::gc::{MAX_DIRECTORY_DEPTH, collect_aged, descendants_are_older};
use std::os::unix::fs::{PermissionsExt, symlink};

#[test]
fn unreadable_and_symlink_descendants_block_collection() {
    let dir = tempfile::tempdir().unwrap();
    let nested = dir.path().join("snapshot/nested");
    std::fs::create_dir_all(&nested).unwrap();
    std::fs::write(nested.join("data"), "data").unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    let cutoff = i128::MAX;
    assert!(descendants_are_older(&root, "snapshot", cutoff));
    std::fs::set_permissions(&nested, std::fs::Permissions::from_mode(0o000)).unwrap();
    assert!(!descendants_are_older(&root, "snapshot", cutoff));
    std::fs::set_permissions(&nested, std::fs::Permissions::from_mode(0o700)).unwrap();
    symlink("nested", dir.path().join("snapshot/link")).unwrap();
    assert!(!descendants_are_older(&root, "snapshot", cutoff));
    assert!(!descendants_are_older(&root, "missing", cutoff));
}

#[test]
fn collects_aged_entries_without_touching_sessions_or_unsafe_trees() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path();
    std::fs::create_dir_all(path.join("workflow-history/a/snapshots/old")).unwrap();
    std::fs::write(path.join("workflow-history/a/snapshots/old/data"), "x").unwrap();
    std::fs::create_dir_all(path.join("workflow-history/a/snapshots/protected/nested")).unwrap();
    let nested = path.join("workflow-history/a/snapshots/protected/nested");
    std::fs::set_permissions(&nested, std::fs::Permissions::from_mode(0o000)).unwrap();
    std::fs::create_dir_all(path.join("events/receipts")).unwrap();
    std::fs::write(path.join("events/receipts/old"), "x").unwrap();
    std::fs::create_dir_all(path.join("sessions")).unwrap();
    std::fs::write(path.join("sessions/payload"), "x").unwrap();
    symlink(path.join("sessions"), path.join("workflow-history/link")).unwrap();
    let root = Root::open(path, false, None).unwrap();
    let report = collect_aged(&root, i128::MAX);
    assert_eq!(report.removed.len(), 2);
    assert!(report.skipped.iter().any(|p| p.ends_with("protected")));
    assert!(report.skipped.iter().any(|p| p.ends_with("link")));
    assert_eq!(report.removed_session_count, 0);
    assert!(path.join("sessions/payload").exists());
    assert!(nested.exists());
    std::fs::set_permissions(nested, std::fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn excessive_nesting_is_retained_instead_of_traversed() {
    let dir = tempfile::tempdir().unwrap();
    let deep = "d/".repeat(MAX_DIRECTORY_DEPTH + 1);
    let snapshot = dir.path().join("workflow-history/a/snapshots/deep");
    std::fs::create_dir_all(snapshot.join(&deep)).unwrap();
    std::fs::create_dir_all(dir.path().join("workflow-history").join(&deep)).unwrap();
    std::fs::create_dir_all(dir.path().join("shallow/d/d")).unwrap();
    let root = Root::open(dir.path(), false, None).unwrap();
    assert!(descendants_are_older(&root, "shallow", i128::MAX));
    let report = collect_aged(&root, i128::MAX);
    assert!(report.removed.is_empty());
    assert!(report.skipped.iter().any(|p| p.ends_with("snapshots/deep")));
    assert!(
        report
            .skipped
            .iter()
            .any(|p| p.starts_with("workflow-history/d/"))
    );
    assert!(snapshot.join(&deep).exists());
}
