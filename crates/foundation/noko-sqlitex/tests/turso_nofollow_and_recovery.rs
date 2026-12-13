#![cfg(unix)]

#[allow(dead_code)]
#[path = "turso_compat/support.rs"]
mod support;

use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions, SqlitexError};
use tokio_util::sync::CancellationToken;

#[test]
fn readonly_snapshot_reads_live_wal_without_mutation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("live.db");
    let live = rusqlite::Connection::open(&path).unwrap();
    live.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (v INTEGER); INSERT INTO t VALUES (42);").unwrap();
    let wal = dir.path().join("live.db-wal");
    let main_before = std::fs::read(&path).unwrap();
    let wal_before = std::fs::read(&wal).unwrap();
    assert!(wal_before.len() > 32);
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let db = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()).unwrap();
    let value: i64 = db
        .connection()
        .query_row("SELECT v FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(value, 42);
    assert_eq!(std::fs::read(&path).unwrap(), main_before);
    assert_eq!(std::fs::read(&wal).unwrap(), wal_before);
    assert!(!dir.path().join("live.db-tshm").exists());
}

#[test]
fn readonly_snapshot_rejects_symlink() {
    let dir = tempfile::tempdir().unwrap();
    let real = dir.path().join("real.db");
    let link = dir.path().join("link.db");
    let conn = rusqlite::Connection::open(&real).unwrap();
    conn.execute_batch("CREATE TABLE t (v INTEGER)").unwrap();
    drop(conn);
    let before = std::fs::read(&real).unwrap();
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    assert!(matches!(
        Database::open(&link, OpenMode::ReadOnly, &opts, CancellationToken::new()),
        Err(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(std::fs::read(real).unwrap(), before);
}

#[test]
fn readonly_snapshot_rejects_wal_symlink_without_mutating_target() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("data.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t (v INTEGER)").unwrap();
    drop(conn);
    let victim = dir.path().join("victim");
    std::fs::write(&victim, b"unchanged").unwrap();
    std::os::unix::fs::symlink(&victim, dir.path().join("data.db-wal")).unwrap();
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    assert!(matches!(
        Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()),
        Err(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(std::fs::read(victim).unwrap(), b"unchanged");
}

#[test]
fn writable_open_rejects_symlink_even_if_legacy_option_is_false() {
    let dir = tempfile::tempdir().unwrap();
    let victim = dir.path().join("victim.db");
    let link = dir.path().join("link.db");
    std::fs::write(&victim, b"unchanged").unwrap();
    std::os::unix::fs::symlink(&victim, &link).unwrap();
    let opts = SqliteOptions {
        nofollow: false,
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    assert!(matches!(
        Database::open(
            &link,
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new()
        ),
        Err(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(std::fs::read(victim).unwrap(), b"unchanged");
}

#[test]
fn writable_io_rejects_sidecar_symlinks_and_replaced_main() {
    use noko_sqlitex::turso::{
        NoFollowIo,
        core::{FileId, IO, OpenFlags},
    };
    use std::os::unix::fs::MetadataExt;

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("main.db");
    let victim = dir.path().join("victim");
    std::fs::write(&path, b"original").unwrap();
    std::fs::write(&victim, b"unchanged").unwrap();
    let meta = std::fs::metadata(&path).unwrap();
    let expected = FileId {
        dev: meta.dev(),
        ino: meta.ino(),
    };
    let io = NoFollowIo::from_native_path(path.clone(), true, true, Some(expected));
    let logical = io.logical_main().to_owned();
    for suffix in ["-wal", "-tshm", "-journal"] {
        let sidecar = dir.path().join(format!("main.db{suffix}"));
        std::os::unix::fs::symlink(&victim, &sidecar).unwrap();
        let requested = format!("{logical}{suffix}");
        assert!(
            io.open_file(&requested, OpenFlags::Create | OpenFlags::NoLock, false)
                .is_err()
        );
        assert!(matches!(
            io.take_open_failure(),
            Some(SqlitexError::SymlinkRejected(_))
        ));
        std::fs::remove_file(sidecar).unwrap();
    }
    let replacement = dir.path().join("replacement");
    std::fs::write(&replacement, b"replacement").unwrap();
    std::fs::rename(replacement, &path).unwrap();
    assert!(io.open_file(&logical, OpenFlags::NoLock, false).is_err());
    assert!(matches!(
        io.take_open_failure(),
        Some(SqlitexError::FileReplaced(_))
    ));
    assert_eq!(std::fs::read(&path).unwrap(), b"replacement");
    assert_eq!(std::fs::read(&victim).unwrap(), b"unchanged");
}

#[cfg(target_os = "linux")]
#[test]
fn non_utf8_uncheckpointed_wal_snapshot() {
    use std::os::unix::ffi::OsStringExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .join(std::ffi::OsString::from_vec(b"db-\xff".to_vec()));
    let mut wal_name = path.as_os_str().to_os_string();
    wal_name.push("-wal");
    let wal = std::path::PathBuf::from(wal_name);
    let live = rusqlite::Connection::open(&path).unwrap();
    live.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (v INTEGER); INSERT INTO t VALUES (37);").unwrap();
    let before = (std::fs::read(&path).unwrap(), std::fs::read(&wal).unwrap());
    assert!(before.1.len() > 32);
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let db = Database::open(
        &path,
        OpenMode::ImmutableReadOnly,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(
        db.connection()
            .query_row("SELECT v FROM t", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        37
    );
    assert_eq!(
        (std::fs::read(path).unwrap(), std::fs::read(wal).unwrap()),
        before
    );
}

#[test]
fn future_schema_preflight_does_not_mutate_source() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("future.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t (v INTEGER); PRAGMA user_version=5;")
        .unwrap();
    drop(conn);
    let before = std::fs::read(&path).unwrap();
    let opts = SqliteOptions {
        max_supported_version: Some(1),
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    assert!(matches!(
        Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new()
        ),
        Err(SqlitexError::FutureSchemaVersion {
            found: 5,
            max_supported: 1
        })
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert!(!dir.path().join("future.db-wal").exists());
    assert!(!dir.path().join("future.db-tshm").exists());
}

#[test]
fn abort_schema_initialization_helper() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_ABORT_DB") else {
        return;
    };
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        std::path::Path::new(&path),
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("BEGIN IMMEDIATE; CREATE TABLE t(v INTEGER); PRAGMA user_version=1;")
        .unwrap();
    std::process::abort();
}

#[test]
fn interrupted_new_schema_transaction_recovers_on_retry() {
    if std::env::var_os("NOKO_TURSO_TEST_ABORT_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("interrupted.db");
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("abort_schema_initialization_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_ABORT_DB", &path)
        .status()
        .unwrap();
    assert!(!status.success());
    let readonly = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let captured = Database::open(
        &path,
        OpenMode::ReadOnly,
        &readonly,
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(captured.user_version().unwrap(), 0);
    assert!(
        !captured
            .table_names()
            .unwrap()
            .iter()
            .any(|name| name == "t")
    );
    drop(captured);
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let retry = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    retry
        .connection()
        .execute_batch("BEGIN IMMEDIATE; CREATE TABLE t(v INTEGER); PRAGMA user_version=1; COMMIT;")
        .unwrap();
    assert_eq!(retry.user_version().unwrap(), 1);
    assert_eq!(
        retry
            .connection()
            .query_row("PRAGMA integrity_check", (), |row| row.get::<_, String>(0))
            .unwrap(),
        "ok"
    );
}

#[test]
fn readonly_snapshot_rejects_corrupt_and_truncated_wal() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("main.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t (v INTEGER)").unwrap();
    drop(conn);
    let main_before = std::fs::read(&path).unwrap();
    let wal = dir.path().join("main.db-wal");
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    for bytes in [vec![0x37, 0x7f, 0x06, 0x82], vec![0; 32]] {
        std::fs::write(&wal, &bytes).unwrap();
        assert!(matches!(
            Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()),
            Err(SqlitexError::CantOpen(_))
        ));
        assert_eq!(std::fs::read(&path).unwrap(), main_before);
        assert_eq!(std::fs::read(&wal).unwrap(), bytes);
    }
}

#[test]
fn held_snapshot_abort_helper() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_HOLD_DB") else {
        return;
    };
    let path = std::path::Path::new(&path);
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let snapshot =
        Database::open(path, OpenMode::ReadOnly, &opts, CancellationToken::new()).unwrap();
    let value: String = snapshot
        .connection()
        .query_row("SELECT v FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(value, "sentinel-private-payload-7283");
    std::fs::write(path.with_extension("ready"), []).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !path.with_extension("abort").exists() {
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    std::process::abort();
}

#[test]
fn held_snapshot_allows_scrub_and_leaves_no_files_after_abort() {
    if std::env::var_os("NOKO_TURSO_TEST_HOLD_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("live.db");
    let scratch = dir.path().join("scratch");
    std::fs::create_dir(&scratch).unwrap();
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch(
        "CREATE TABLE t(v TEXT); INSERT INTO t VALUES ('sentinel-private-payload-7283');",
    )
    .unwrap();
    drop(conn);
    let mut child = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("held_snapshot_abort_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_HOLD_DB", &path)
        .env("TMPDIR", &scratch)
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !path.with_extension("ready").exists() {
        if let Some(status) = child.try_wait().unwrap() {
            panic!("reader exited before ready: {status}");
        }
        if std::time::Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("reader did not open snapshot");
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    assert_eq!(std::fs::read_dir(&scratch).unwrap().count(), 0);
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("PRAGMA secure_delete=ON; DELETE FROM t; VACUUM;")
        .unwrap();
    drop(conn);
    let bytes = std::fs::read(&path).unwrap();
    assert!(
        !bytes
            .windows(b"sentinel-private-payload-7283".len())
            .any(|w| w == b"sentinel-private-payload-7283")
    );
    std::fs::write(path.with_extension("abort"), []).unwrap();
    assert!(!child.wait().unwrap().success());
    assert_eq!(std::fs::read_dir(scratch).unwrap().count(), 0);
}

#[test]
fn pwrite_fault_during_initialization_is_recoverable() {
    use std::sync::Arc;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pwrite.db");
    let plan = Arc::new(support::FaultPlan {
        fail_pwrite_suffix: Some(("pwrite.db".into(), 1)),
        ..Default::default()
    });
    let io = Arc::new(support::FaultIo::new(&path, plan));
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let result = Database::open_with_io(
        io,
        path.to_str().unwrap(),
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .and_then(|db| {
        db.connection().execute_batch(
            "BEGIN IMMEDIATE; CREATE TABLE t(v INTEGER); PRAGMA user_version=1; COMMIT",
        )
    });
    assert!(result.is_err(), "injected pwrite must fail");
    let retry = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    retry.connection().execute_batch("BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS t(v INTEGER); PRAGMA user_version=1; COMMIT").unwrap();
    assert_eq!(retry.user_version().unwrap(), 1);
    assert_eq!(
        retry
            .connection()
            .query_row("PRAGMA integrity_check", (), |row| row.get::<_, String>(0))
            .unwrap(),
        "ok"
    );
}

#[test]
fn committed_wal_abort_helper() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_WAL_DB") else {
        return;
    };
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        std::path::Path::new(&path),
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch(
            "CREATE TABLE t(v INTEGER); INSERT INTO t SELECT value FROM generate_series(1,50)",
        )
        .unwrap();
    std::process::abort();
}

#[test]
fn abort_wal_reopen_helper() {
    use std::sync::Arc;
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_ABORT_REOPEN") else {
        return;
    };
    let path = std::path::Path::new(&path);
    let fault = Arc::new(support::FaultPlan {
        abort_on_pread_suffix: Some(("-wal".into(), 1)),
        ..Default::default()
    });
    let io = Arc::new(support::FaultIo::new(path, fault));
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let _ = Database::open_with_io(
        io,
        path.to_str().unwrap(),
        OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    );
    panic!("WAL pread did not abort");
}

#[test]
fn interrupted_wal_reopen_fault_recovers_committed_rows() {
    use std::sync::Arc;
    if std::env::var_os("NOKO_TURSO_TEST_WAL_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("wal.db");
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("committed_wal_abort_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_WAL_DB", &path)
        .status()
        .unwrap();
    assert!(!status.success());
    assert!(
        std::fs::metadata(dir.path().join("wal.db-wal"))
            .unwrap()
            .len()
            > 32
    );
    let fault = Arc::new(support::FaultPlan {
        fail_pread_suffix: Some(("-wal".into(), 1)),
        ..Default::default()
    });
    let io = Arc::new(support::FaultIo::new(&path, fault));
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    assert!(
        Database::open_with_io(
            io,
            path.to_str().unwrap(),
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new()
        )
        .is_err()
    );
    let aborted = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("abort_wal_reopen_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_ABORT_REOPEN", &path)
        .status()
        .unwrap();
    use std::os::unix::process::ExitStatusExt;
    assert_eq!(aborted.signal(), Some(6));
    let retry = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(
        retry
            .connection()
            .query_row("SELECT count(*) FROM t", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        50
    );
    assert_eq!(
        retry
            .connection()
            .query_row("PRAGMA integrity_check", (), |row| row.get::<_, String>(0))
            .unwrap(),
        "ok"
    );
}

#[test]
fn overlapping_snapshots_keep_distinct_wal_generations() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("generations.db");
    let live = rusqlite::Connection::open(&path).unwrap();
    live.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t(v INTEGER); INSERT INTO t VALUES (1); PRAGMA user_version=1;").unwrap();
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let a = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()).unwrap();
    live.execute_batch("INSERT INTO t VALUES (2); PRAGMA user_version=2;")
        .unwrap();
    let b = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()).unwrap();
    let count = |db: &Database| {
        db.connection()
            .query_row("SELECT count(*) FROM t", (), |row| row.get::<_, i64>(0))
            .unwrap()
    };
    assert_eq!((a.user_version().unwrap(), count(&a)), (1, 1));
    assert_eq!((b.user_version().unwrap(), count(&b)), (2, 2));
}

#[test]
fn readonly_capture_succeeds_in_nonwritable_directory() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let inner = dir.path().join("readonly");
    std::fs::create_dir(&inner).unwrap();
    let path = inner.join("data.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t(v INTEGER); INSERT INTO t VALUES (17)")
        .unwrap();
    drop(conn);
    let before = std::fs::read(&path).unwrap();
    std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o500)).unwrap();
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let result = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new());
    std::fs::set_permissions(&inner, std::fs::Permissions::from_mode(0o700)).unwrap();
    let db = result.unwrap();
    assert_eq!(
        db.connection()
            .query_row("SELECT v FROM t", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        17
    );
    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert_eq!(std::fs::read_dir(inner).unwrap().count(), 1);
}

#[test]
fn readonly_capture_refuses_unreadable_wal() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("data.db");
    let conn = rusqlite::Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t(v INTEGER)").unwrap();
    drop(conn);
    let wal = dir.path().join("data.db-wal");
    std::fs::write(&wal, [0; 32]).unwrap();
    std::fs::set_permissions(&wal, std::fs::Permissions::from_mode(0o0)).unwrap();
    assert_eq!(
        std::fs::File::open(&wal).unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::read_only_default()
    };
    let result = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new());
    std::fs::set_permissions(&wal, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(matches!(result, Err(SqlitexError::CantOpen(_))));
}

#[test]
fn writable_io_rejects_leaf_swapped_to_symlink_before_open() {
    use noko_sqlitex::turso::{
        NoFollowIo,
        core::{IO, OpenFlags},
    };
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("data.db");
    let victim = dir.path().join("victim");
    std::fs::write(&path, b"original").unwrap();
    std::fs::write(&victim, b"unchanged").unwrap();
    let io = NoFollowIo::from_native_path(path.clone(), true, true, None);
    let logical = io.logical_main().to_owned();
    std::fs::remove_file(&path).unwrap();
    std::os::unix::fs::symlink(&victim, &path).unwrap();
    assert!(io.open_file(&logical, OpenFlags::NoLock, false).is_err());
    assert!(matches!(
        io.take_open_failure(),
        Some(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(std::fs::read(victim).unwrap(), b"unchanged");
}

fn sidecarless_writable_opts() -> SqliteOptions {
    SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    }
}

/// Creates a database with one row, checkpoints with TRUNCATE, closes it, and
/// deletes every sidecar so only the main file remains on disk.
fn create_checkpointed_sidecarless_db(dir: &std::path::Path) -> std::path::PathBuf {
    let path = dir.join("checkpointed.db");
    let opts = sidecarless_writable_opts();
    let db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE t (v INTEGER); INSERT INTO t VALUES (7);")
        .unwrap();
    db.connection()
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |_| Ok(()))
        .unwrap();
    db.close().unwrap();
    for suffix in ["-wal", "-tshm", "-wal-tshm", "-journal"] {
        let sidecar = dir.join(format!("checkpointed.db{suffix}"));
        if std::fs::symlink_metadata(&sidecar).is_ok() {
            std::fs::remove_file(&sidecar).unwrap();
        }
    }
    path
}

#[test]
fn read_write_existing_recreates_missing_sidecars_after_truncate_checkpoint() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    let path = create_checkpointed_sidecarless_db(dir.path());
    let opts = sidecarless_writable_opts();
    let db = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    let value: i64 = db
        .connection()
        .query_row("SELECT v FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(value, 7);
    db.connection()
        .execute("INSERT INTO t VALUES (8)", ())
        .unwrap();
    let count: i64 = db
        .connection()
        .query_row("SELECT COUNT(*) FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(count, 2);
    let wal = dir.path().join("checkpointed.db-wal");
    let wal_meta = std::fs::symlink_metadata(&wal).unwrap();
    assert!(wal_meta.file_type().is_file());
    assert_eq!(wal_meta.permissions().mode() & 0o777, 0o600);
    for suffix in ["-tshm", "-wal-tshm"] {
        let sidecar = dir.path().join(format!("checkpointed.db{suffix}"));
        if let Ok(meta) = std::fs::symlink_metadata(&sidecar) {
            assert!(meta.file_type().is_file());
            assert_eq!(meta.permissions().mode() & 0o777, 0o600, "{suffix}");
        }
    }
    db.close().unwrap();

    let reopened = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    let count: i64 = reopened
        .connection()
        .query_row("SELECT COUNT(*) FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(count, 2);
}

#[test]
fn read_write_existing_never_creates_absent_main() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("absent.db");
    let opts = sidecarless_writable_opts();
    assert!(
        Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new()
        )
        .is_err()
    );
    assert!(std::fs::symlink_metadata(&path).is_err());
    for suffix in ["-wal", "-tshm", "-wal-tshm"] {
        assert!(std::fs::symlink_metadata(dir.path().join(format!("absent.db{suffix}"))).is_err());
    }
}

#[test]
fn nofollow_io_never_creates_main_when_it_must_exist() {
    use noko_sqlitex::turso::{
        NoFollowIo,
        core::{IO, OpenFlags},
    };

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("absent.db");
    let io = NoFollowIo::from_native_path(path.clone(), true, true, None);
    let logical = io.logical_main().to_owned();
    assert!(
        io.open_file(&logical, OpenFlags::Create | OpenFlags::NoLock, false)
            .is_err()
    );
    assert!(io.open_file(&logical, OpenFlags::NoLock, false).is_err());
    assert!(std::fs::symlink_metadata(&path).is_err());
}

#[test]
fn read_write_existing_rejects_symlinked_wal_on_sidecarless_db() {
    for suffix in ["-wal", "-tshm"] {
        let dir = tempfile::tempdir().unwrap();
        let path = create_checkpointed_sidecarless_db(dir.path());
        let victim = dir.path().join("victim");
        std::fs::write(&victim, b"unchanged").unwrap();
        std::os::unix::fs::symlink(&victim, dir.path().join(format!("checkpointed.db{suffix}")))
            .unwrap();
        let opts = sidecarless_writable_opts();
        let result = Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new(),
        );
        assert!(
            matches!(result, Err(SqlitexError::SymlinkRejected(_))),
            "{suffix}: {:?}",
            result.err()
        );
        assert_eq!(std::fs::read(&victim).unwrap(), b"unchanged");
    }
}
