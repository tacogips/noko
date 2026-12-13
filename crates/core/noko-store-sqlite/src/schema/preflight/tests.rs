//! The wal-index is pinned by identity; every other entry is pinned by content.
use super::*;
use crate::schema::staged::StagedCopy;
use rusqlite::Connection;
use std::os::unix::fs::{FileExt, PermissionsExt};
use tempfile::TempDir;

const DB: &str = "probe.sqlite";

/// A WAL database with unflushed frames and a live connection that keeps the
/// `-wal` and `-shm` sidecars in place, as a second noko process would.
fn live_store() -> (TempDir, Connection) {
    let dir = tempfile::tempdir().expect("temporary root");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let connection = Connection::open(dir.path().join(DB)).unwrap();
    connection
        .query_row("PRAGMA journal_mode = WAL", [], |row| {
            row.get::<_, String>(0)
        })
        .unwrap();
    connection
        .execute_batch("PRAGMA wal_autocheckpoint = 0; CREATE TABLE t(x); INSERT INTO t VALUES(1);")
        .unwrap();
    for suffix in ["-wal", "-shm"] {
        assert!(dir.path().join(format!("{DB}{suffix}")).is_file());
    }
    (dir, connection)
}

fn flip_byte(path: &Path, offset: u64) {
    let file = std::fs::OpenOptions::new()
        .write(true)
        .read(true)
        .open(path)
        .unwrap();
    let mut byte = [0_u8; 1];
    file.read_exact_at(&mut byte, offset).unwrap();
    file.write_all_at(&[byte[0] ^ 0xff], offset).unwrap();
}

#[test]
fn wal_index_rewritten_in_place_by_a_live_connection_is_not_a_mutation() {
    let (dir, connection) = live_store();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    assert!(pinned.entries[SHM_INDEX].is_some());

    flip_byte(&dir.path().join(format!("{DB}-shm")), 40);
    connection
        .query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))
        .unwrap();

    pinned.verify_unchanged().unwrap();
    let copy = StagedCopy::create(&pinned).unwrap();
    assert!(copy.main.is_file());
}

#[test]
fn wal_index_growth_is_not_a_mutation() {
    let (dir, _connection) = live_store();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    let shm = std::fs::OpenOptions::new()
        .write(true)
        .open(dir.path().join(format!("{DB}-shm")))
        .unwrap();
    shm.set_len(65536).unwrap();
    pinned.verify_unchanged().unwrap();
}

#[test]
fn replaced_wal_index_is_a_mutation() {
    let (dir, _connection) = live_store();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    let shm = dir.path().join(format!("{DB}-shm"));
    let other = dir.path().join("other");
    std::fs::write(&other, vec![0_u8; 32768]).unwrap();
    std::fs::rename(&other, &shm).unwrap();
    assert!(matches!(
        pinned.verify_unchanged(),
        Err(StoreError::ConcurrentProbeMutation)
    ));
}

#[test]
fn symlinked_wal_index_is_rejected() {
    let (dir, _connection) = live_store();
    let shm = dir.path().join(format!("{DB}-shm"));
    std::fs::remove_file(&shm).unwrap();
    std::os::unix::fs::symlink(dir.path().join(DB), &shm).unwrap();
    assert!(PinnedInspection::open_file(dir.path(), DB).is_err());
}

#[test]
fn rewritten_wal_main_or_journal_content_is_a_mutation() {
    for name in [format!("{DB}-wal"), DB.to_owned()] {
        let (dir, _connection) = live_store();
        let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
        flip_byte(&dir.path().join(&name), 100);
        assert!(
            matches!(
                pinned.verify_unchanged(),
                Err(StoreError::ConcurrentProbeMutation)
            ),
            "{name}"
        );
    }
    let (dir, _connection) = live_store();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    std::fs::write(dir.path().join(format!("{DB}-journal")), b"x").unwrap();
    assert!(pinned.verify_unchanged().is_err());
}
