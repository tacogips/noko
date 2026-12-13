//! Shared-memory indexes are pinned by identity; every other entry by content.
use super::*;
use crate::schema::staged;
use crate::test_db::TestDb;
use std::os::unix::fs::{FileExt, PermissionsExt};
use tempfile::TempDir;

const DB: &str = "probe.sqlite";

/// A multi-process WAL database with unflushed frames and a live connection
/// that keeps the `-wal` and `-tshm` sidecars in place, as a second noko process
/// would. A legacy SQLite `-shm` is planted to cover its identity pinning.
fn live_store() -> (TempDir, TestDb) {
    let dir = tempfile::tempdir().expect("temporary root");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let connection = TestDb::open(dir.path().join(DB)).unwrap();
    connection
        .execute_batch("PRAGMA wal_autocheckpoint = 0; CREATE TABLE t(x); INSERT INTO t VALUES(1);")
        .unwrap();
    std::fs::write(dir.path().join(format!("{DB}-shm")), vec![0_u8; 32768]).unwrap();
    for suffix in ["-wal", "-tshm", "-shm"] {
        assert!(
            dir.path().join(format!("{DB}{suffix}")).is_file(),
            "{suffix}"
        );
    }
    assert!(
        std::fs::metadata(dir.path().join(format!("{DB}-wal")))
            .unwrap()
            .len()
            > 0
    );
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
fn shared_memory_rewritten_in_place_is_not_a_mutation() {
    let (dir, connection) = live_store();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    assert!(pinned.entries[SHM_INDEX].is_some());
    assert!(pinned.entries[TSHM_INDEX].is_some());
    flip_byte(&dir.path().join(format!("{DB}-shm")), 40);
    connection
        .query_row("SELECT count(*) FROM t", (), |r| r.get::<_, i64>(0))
        .unwrap();
    pinned.verify_unchanged().unwrap();
    let snapshot = staged::open_snapshot(&pinned).unwrap();
    let count: i64 = snapshot
        .connection()
        .query_row("SELECT count(*) FROM t", (), |r| r.get(0))
        .unwrap();
    assert_eq!(count, 1);
}

#[test]
fn shared_memory_growth_is_not_a_mutation() {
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
fn replaced_shared_memory_index_is_a_mutation() {
    for suffix in ["-shm", "-tshm"] {
        let (dir, _connection) = live_store();
        let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
        let index = dir.path().join(format!("{DB}{suffix}"));
        let other = dir.path().join("other");
        std::fs::write(&other, vec![0_u8; 32768]).unwrap();
        std::fs::rename(&other, &index).unwrap();
        assert!(
            matches!(
                pinned.verify_unchanged(),
                Err(StoreError::ConcurrentProbeMutation)
            ),
            "{suffix}"
        );
    }
}

#[test]
fn symlinked_shared_memory_index_is_rejected() {
    for suffix in ["-shm", "-tshm"] {
        let (dir, _connection) = live_store();
        let index = dir.path().join(format!("{DB}{suffix}"));
        std::fs::remove_file(&index).unwrap();
        std::os::unix::fs::symlink(dir.path().join(DB), &index).unwrap();
        assert!(
            PinnedInspection::open_file(dir.path(), DB).is_err(),
            "{suffix}"
        );
        assert!(
            PinnedInspection::open_identity(dir.path(), DB).is_err(),
            "{suffix}"
        );
    }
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

#[test]
fn hot_rollback_journal_fails_closed_without_staging() {
    let (dir, _connection) = live_store();
    std::fs::write(dir.path().join(format!("{DB}-journal")), b"journal").unwrap();
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    assert!(matches!(
        staged::open_snapshot(&pinned),
        Err(StoreError::Backend(message)) if message.contains("rollback journal")
    ));
}

#[test]
fn snapshot_capture_creates_no_named_staging_files() {
    let (dir, _connection) = live_store();
    let tmp = std::env::temp_dir();
    let staging = |root: &Path| -> Vec<String> {
        std::fs::read_dir(root)
            .unwrap()
            .filter_map(Result::ok)
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| {
                name.starts_with("noko-schema-") || name.starts_with("noko-mem-snapshot")
            })
            .collect()
    };
    let before = staging(&tmp);
    let pinned = PinnedInspection::open_file(dir.path(), DB).unwrap();
    let snapshot = staged::open_snapshot(&pinned).unwrap();
    assert_eq!(staging(&tmp), before);
    let entries = std::fs::read_dir(dir.path()).unwrap().count();
    drop(snapshot);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), entries);
    assert_eq!(staging(&tmp), before);
}
