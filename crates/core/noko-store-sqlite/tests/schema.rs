#![cfg(unix)]
use noko_session::store::StoreError;
use noko_store_sqlite::schema;
use rusqlite::Connection;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn temp_root() -> TempDir {
    let temp = tempfile::tempdir().expect("temporary root");
    std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700))
        .expect("private root");
    temp
}
fn fixture(root: &TempDir, generation: u32) -> std::path::PathBuf {
    let path = root.path().join("runtime-message-log.sqlite");
    let connection = Connection::open(&path).expect("fixture");
    connection
        .execute_batch(&format!(
            "PRAGMA journal_mode=DELETE; PRAGMA user_version={generation};"
        ))
        .expect("stamp");
    drop(connection);
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
        .expect("private database");
    path
}
#[test]
fn ordinary_delete_migrations_enter_wal_in_autocommit() {
    for generation in 9..=12 {
        let root = temp_root();
        fixture(&root, generation);
        let db = schema::open(&root.path().canonicalize().expect("resolved root"))
            .expect("open and migrate");
        assert_eq!(db.user_version().expect("version"), 13);
        assert_eq!(db.journal_mode().expect("mode").to_ascii_lowercase(), "wal");
    }
}
#[test]
fn new_store_initializes_generation_thirteen() {
    let root = temp_root();
    let db = schema::open(&root.path().canonicalize().expect("resolved root")).expect("create");
    assert_eq!(db.user_version().expect("version"), 13);
}
#[test]
fn newer_store_and_orphan_journal_remain_untouched() {
    let root = temp_root();
    let path = fixture(&root, 14);
    let before = std::fs::read(&path).expect("before");
    assert!(matches!(
        schema::open(&root.path().canonicalize().expect("resolved root")),
        Err(StoreError::FutureSchemaVersion { found: 14, .. })
    ));
    assert_eq!(std::fs::read(&path).expect("after"), before);
    let root = temp_root();
    let journal = root.path().join("runtime-message-log.sqlite-journal");
    std::fs::write(&journal, b"retained").expect("journal");
    assert!(matches!(
        schema::open(&root.path().canonicalize().expect("resolved root")),
        Err(StoreError::OrphanSidecarsPresent { .. })
    ));
    assert_eq!(std::fs::read(journal).expect("after"), b"retained");
}
#[test]
fn populated_unknown_legacy_layout_is_not_stamped() {
    let root = temp_root();
    let path = fixture(&root, 9);
    let connection = Connection::open(&path).expect("open fixture");
    connection
        .execute_batch(
            "CREATE TABLE old_data (value TEXT); INSERT INTO old_data VALUES ('preserve');",
        )
        .expect("fixture data");
    drop(connection);
    let before = std::fs::read(&path).expect("before");
    assert!(schema::open(&root.path().canonicalize().expect("resolved root")).is_err());
    assert_eq!(std::fs::read(&path).expect("after"), before);
}
