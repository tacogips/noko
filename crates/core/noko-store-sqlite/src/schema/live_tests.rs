//! Admission never opens descriptors on an inode this process holds open.
use super::{live, open, open_strict_read_only};
use std::os::unix::fs::{MetadataExt, PermissionsExt};

fn private_root() -> tempfile::TempDir {
    let dir = tempfile::tempdir().expect("temporary root");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

#[test]
fn admitted_database_is_live_until_dropped() {
    let dir = private_root();
    let root = dir.path().canonicalize().unwrap();
    let db = open(&root).unwrap();
    let meta = std::fs::metadata(root.join("runtime-message-log.sqlite")).unwrap();
    let id = (meta.dev(), meta.ino());
    assert!(live::is_live(id));
    let second = open(&root).unwrap();
    drop(db);
    assert!(live::is_live(id));
    drop(second);
    assert!(!live::is_live(id));
}

#[test]
fn read_only_open_of_live_store_is_query_only_and_sees_commits() {
    let dir = private_root();
    let root = dir.path().canonicalize().unwrap();
    let db = open(&root).unwrap();
    db.connection()
        .execute_batch("CREATE TABLE live_probe(v INTEGER); INSERT INTO live_probe VALUES (7);")
        .unwrap();
    let read_only = open_strict_read_only(&root).unwrap();
    let value: i64 = read_only
        .connection()
        .query_row("SELECT v FROM live_probe", (), |row| row.get(0))
        .unwrap();
    assert_eq!(value, 7);
    assert!(
        read_only
            .connection()
            .execute("INSERT INTO live_probe VALUES (8)", ())
            .is_err()
    );
}
