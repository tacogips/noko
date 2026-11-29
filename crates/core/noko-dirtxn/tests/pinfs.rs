use noko_dirtxn::pinfs::{PinnedRoot, canonical_directories, read_within, validate_topology};
use std::{collections::BTreeSet, path::Path};

#[test]
fn topology_and_identity_are_checked() {
    let temp = tempfile::tempdir().unwrap();
    let pinned = PinnedRoot::open_anchored(temp.path(), Path::new("a/b"), true, None).unwrap();
    std::fs::create_dir(temp.path().join("a/b/sub")).unwrap();
    std::fs::write(temp.path().join("a/b/sub/item"), b"data").unwrap();
    let files = BTreeSet::from(["sub/item".to_owned()]);
    let dirs = canonical_directories(&files.iter().cloned().collect::<Vec<_>>()).unwrap();
    validate_topology(pinned.root(), &files, &dirs).unwrap();
    assert_eq!(
        read_within(&temp.path().join("a/b/sub/item"), &pinned, 4).unwrap(),
        b"data"
    );
    assert!(read_within(&temp.path().join("a/b/sub/item"), &pinned, 3).is_err());
    std::fs::write(temp.path().join("a/b/extra"), b"x").unwrap();
    assert!(validate_topology(pinned.root(), &files, &dirs).is_err());
    std::fs::rename(temp.path().join("a/b"), temp.path().join("a/old")).unwrap();
    std::fs::create_dir(temp.path().join("a/b")).unwrap();
    assert!(pinned.require_configured_path_identity().is_err());
}

#[test]
fn detached_record_roundtrip_and_marker_preservation() {
    use noko_dirtxn::pinfs::Detached;
    let temp = tempfile::tempdir().unwrap();
    let detached = Detached::create(temp.path()).unwrap();
    let path = detached.path().to_owned();
    let value = serde_json::json!({"z": 2, "a": 1});
    detached.write_record("record.json", &value).unwrap();
    let read: serde_json::Value = detached.read_record("record.json", 1024).unwrap();
    assert_eq!(read, value);
    detached
        .root()
        .write_atomic("record.json.sha256", b"invalid\n", 0o600)
        .unwrap();
    assert!(
        detached
            .read_record::<serde_json::Value>("record.json", 1024)
            .is_err()
    );
    detached
        .root()
        .write_atomic("active.json", b"{}", 0o600)
        .unwrap();
    detached.close().unwrap();
    assert!(path.exists());
}
