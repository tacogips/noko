use noko_registry::wfhistory::snapshots::SnapshotStore;
use std::fs;

#[test]
fn history_root_rejects_escaping_overlapping_and_symlink_paths() {
    use std::os::unix::fs::symlink;

    let temporary = tempfile::tempdir().unwrap();
    let scope = temporary.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir(&ownership).unwrap();
    fs::create_dir(history.join("nested")).unwrap();
    fs::create_dir(ownership.join("nested")).unwrap();
    symlink(&history, scope.join("link")).unwrap();

    assert!(SnapshotStore::open(&scope, &history, &ownership).is_ok());
    assert!(SnapshotStore::open(&history, &ownership, &history).is_err());
    assert!(SnapshotStore::open(&scope, &history, &history.join("nested")).is_err());
    assert!(SnapshotStore::open(&scope, &ownership.join("nested"), &ownership).is_err());
    assert!(SnapshotStore::open(&scope, &scope.join("link"), &ownership).is_err());
    assert!(SnapshotStore::open(&scope, &scope.join("history/../ownership"), &history).is_err());
}

#[test]
fn history_root_replacement_is_detected_before_store_operations() {
    let temporary = tempfile::tempdir().unwrap();
    let scope = temporary.path().canonicalize().unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir(&ownership).unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    fs::rename(&history, scope.join("old-history")).unwrap();
    fs::create_dir(&history).unwrap();
    assert!(
        store
            .publish("first", "owner", "workflow", b"data")
            .is_err()
    );
    assert!(store.read("first", "owner").is_err());
    assert!(!history.join("snapshots").exists());
}

#[test]
fn history_scope_replacement_is_detected_before_store_operations() {
    let temporary = tempfile::tempdir().unwrap();
    let parent = temporary.path().canonicalize().unwrap();
    let scope = parent.join("scope");
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&scope).unwrap();
    fs::create_dir(&history).unwrap();
    fs::create_dir(&ownership).unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    fs::rename(&scope, parent.join("old-scope")).unwrap();
    fs::create_dir(&scope).unwrap();
    fs::create_dir(&history).unwrap();
    fs::create_dir(&ownership).unwrap();
    assert!(
        store
            .publish("first", "owner", "workflow", b"data")
            .is_err()
    );
    assert!(!history.join("snapshots").exists());
    assert!(!parent.join("old-scope/history/snapshots").exists());
}
