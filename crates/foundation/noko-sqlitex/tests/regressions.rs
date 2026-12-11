use noko_sqlitex::{
    Database, Migration, Migrator, OpenMode, SqlValue, SqliteOptions, SqlitexError,
    TransactionBehavior, Txn,
};
use rusqlite::Connection;
use std::{
    fs, thread,
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

fn migrate(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
    tx.execute("CREATE TABLE x (v INTEGER)", [])?;
    Ok(())
}
fn db(path: &std::path::Path) -> Database {
    Database::open(
        path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap()
}
#[test]
fn future_schema_does_not_mutate() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let c = Connection::open(&path).unwrap();
    c.execute_batch("PRAGMA journal_mode=DELETE; PRAGMA user_version=2;")
        .unwrap();
    drop(c);
    let before = fs::read(&path).unwrap();
    assert!(matches!(
        Migrator::open_and_migrate(
            &path,
            &SqliteOptions::default(),
            1,
            &[],
            CancellationToken::new()
        ),
        Err(SqlitexError::FutureSchemaVersion {
            found: 2,
            max_supported: 1
        })
    ));
    assert_eq!(before, fs::read(&path).unwrap());
    assert!(!dir.path().canonicalize().unwrap().join("db-wal").exists());
    assert!(!dir.path().canonicalize().unwrap().join("db-shm").exists());
    let c = Connection::open(&path).unwrap();
    assert_eq!(
        c.pragma_query_value(None, "journal_mode", |r| r.get::<_, String>(0))
            .unwrap(),
        "delete"
    );
}
#[test]
fn supported_schema_migrates_and_enables_wal() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    drop(Connection::open(&path).unwrap());
    let (db, report) = Migrator::open_and_migrate(
        &path,
        &SqliteOptions::default(),
        1,
        &[Migration {
            from_version: 0,
            to_version: 1,
            apply: migrate,
        }],
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(report.final_version, 1);
    assert_eq!(report.applied_steps, 1);
    assert_eq!(db.journal_mode().unwrap(), "wal");
}
#[test]
fn feature_probe_blob_and_json_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let db = db(&dir.path().canonicalize().unwrap().join("db"));
    noko_sqlitex::probe_features(db.connection(), true, true).unwrap();
    noko_sqlitex::probe_wal(db.connection()).unwrap();
    let (kind, len): (String, i64) = db
        .connection()
        .query_row(
            "SELECT typeof(?1),length(?1)",
            [&SqlValue::Blob(vec![])],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!((kind.as_str(), len), ("blob", 0));
    let (a, b): (String, String) = db
        .connection()
        .query_row(
            "SELECT json_array(d), json_array(json(d)) FROM (SELECT json('{\"k\":1}') AS d)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&a).unwrap(),
        serde_json::json!(["{\"k\":1}"])
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&b).unwrap(),
        serde_json::json!([{"k":1}])
    );
}
#[test]
fn rollback_shared_transaction() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = db(&dir.path().canonicalize().unwrap().join("db"));
    db.connection()
        .execute_batch("CREATE TABLE a(v); CREATE TABLE b(v);")
        .unwrap();
    let result: Result<(), SqlitexError> =
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.execute("INSERT INTO a VALUES(1)", [])?;
            tx.execute("INSERT INTO b VALUES(2)", [])?;
            Err(SqlitexError::Busy)
        });
    assert!(result.is_err());
    for t in ["a", "b"] {
        assert_eq!(
            db.connection()
                .query_row(&format!("SELECT count(*) FROM {t}"), [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
}
#[test]
fn read_only_preserves_file_and_does_not_create() {
    let dir = tempfile::tempdir().unwrap();
    let absent = dir.path().canonicalize().unwrap().join("missing");
    assert!(
        Database::open(
            &absent,
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new()
        )
        .is_err()
    );
    assert!(!absent.exists());
    let path = dir.path().canonicalize().unwrap().join("db");
    drop(Connection::open(&path).unwrap());
    let before = fs::read(&path).unwrap();
    drop(
        Database::open(
            &path,
            OpenMode::StrictReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new(),
        )
        .unwrap(),
    );
    assert_eq!(before, fs::read(path).unwrap());
}
#[cfg(unix)]
#[test]
fn symlink_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    drop(Connection::open(&path).unwrap());
    let before = fs::read(&path).unwrap();
    let link = dir.path().canonicalize().unwrap().join("link");
    std::os::unix::fs::symlink(&path, &link).unwrap();
    assert!(matches!(
        Database::open(
            &link,
            OpenMode::ReadWriteCreate,
            &SqliteOptions::default(),
            CancellationToken::new()
        ),
        Err(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(before, fs::read(path).unwrap());
}
#[test]
fn cancellation_interrupts_busy_wait() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let a = db(&path);
    let token = CancellationToken::new();
    let mut b = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    a.connection().execute_batch("BEGIN IMMEDIATE").unwrap();
    let worker = thread::spawn(move || {
        thread::sleep(Duration::from_millis(50));
        token.cancel();
    });
    let start = Instant::now();
    let result: Result<(), SqlitexError> =
        b.with_transaction(TransactionBehavior::Immediate, |_| Ok(()));
    worker.join().unwrap();
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
    assert!(start.elapsed() < Duration::from_secs(2));
}
#[test]
fn cancellation_interrupts_recursive_query() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let token = CancellationToken::new();
    let db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    let worker = thread::spawn(move || {
        thread::sleep(Duration::from_millis(50));
        token.cancel();
    });
    let result = db.connection().query_row("WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) FROM n", [], |r| r.get::<_,i64>(0)).map_err(SqlitexError::from);
    worker.join().unwrap();
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
}

#[test]
fn raw_busy_handler_waits_for_release_and_respects_timeout() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let a = db(&path);
    let opts = SqliteOptions {
        busy_timeout: Duration::from_millis(400),
        ..SqliteOptions::default()
    };
    let b = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    a.connection().execute_batch("BEGIN IMMEDIATE").unwrap();
    let release = thread::spawn(move || {
        thread::sleep(Duration::from_millis(100));
        a.connection().execute_batch("ROLLBACK").unwrap();
    });
    let start = Instant::now();
    b.connection()
        .execute_batch("BEGIN IMMEDIATE; ROLLBACK;")
        .unwrap();
    assert!(start.elapsed() >= Duration::from_millis(75));
    release.join().unwrap();

    let a = db(&path);
    let opts = SqliteOptions {
        busy_timeout: Duration::from_millis(90),
        ..SqliteOptions::default()
    };
    let b = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    a.connection().execute_batch("BEGIN IMMEDIATE").unwrap();
    let start = Instant::now();
    assert!(matches!(
        SqlitexError::from(b.connection().execute_batch("BEGIN IMMEDIATE").unwrap_err()),
        SqlitexError::Busy
    ));
    assert!(start.elapsed() >= Duration::from_millis(70));
    assert!(start.elapsed() < Duration::from_secs(1));
}

#[test]
fn raw_busy_handler_stops_after_cancellation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let a = db(&path);
    let token = CancellationToken::new();
    let b = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    a.connection().execute_batch("BEGIN IMMEDIATE").unwrap();
    let signal = thread::spawn(move || {
        thread::sleep(Duration::from_millis(50));
        token.cancel();
    });
    let start = Instant::now();
    assert!(b.connection().execute_batch("BEGIN IMMEDIATE").is_err());
    assert!(start.elapsed() < Duration::from_secs(1));
    signal.join().unwrap();
}

#[test]
fn cancellation_before_raw_query_and_transaction_rolls_back() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let token = CancellationToken::new();
    let mut db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    db.connection().execute_batch("CREATE TABLE t(v)").unwrap();
    let result: Result<(), SqlitexError> =
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.execute("INSERT INTO t VALUES(1)", [])?;
            token.cancel();
            thread::sleep(Duration::from_millis(35));
            assert!(matches!(
                tx.execute("INSERT INTO t VALUES(2)", []),
                Err(SqlitexError::Cancelled)
            ));
            Ok(())
        });
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
    let raw_result = db.connection().query_row("WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) FROM n", [], |r| r.get::<_,i64>(0));
    assert!(matches!(
        SqlitexError::from(raw_result.unwrap_err()),
        SqlitexError::Cancelled
    ));
    drop(db);
    let c = Connection::open(&path).unwrap();
    assert_eq!(
        c.query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn migration_rechecks_version_after_acquiring_writer_lock() {
    use std::sync::{Arc, mpsc};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let holder = db(&path);
    holder
        .connection()
        .execute_batch("BEGIN IMMEDIATE")
        .unwrap();
    let (tx, rx) = mpsc::channel();
    let hook = Arc::new(move |_: &Connection| {
        tx.send(()).unwrap();
        Ok(())
    });
    let opts = SqliteOptions {
        enable_wal: false,
        after_open: Some(hook),
        ..SqliteOptions::default()
    };
    let child_path = path.clone();
    let worker = thread::spawn(move || {
        Migrator::open_and_migrate(
            &child_path,
            &opts,
            1,
            &[Migration {
                from_version: 0,
                to_version: 1,
                apply: migrate,
            }],
            CancellationToken::new(),
        )
        .map(|(_, r)| r)
    });
    rx.recv_timeout(Duration::from_secs(2)).unwrap();
    holder
        .connection()
        .execute_batch("PRAGMA user_version=2; COMMIT")
        .unwrap();
    assert!(matches!(
        worker.join().unwrap(),
        Err(SqlitexError::FutureSchemaVersion {
            found: 2,
            max_supported: 1
        })
    ));
    assert_eq!(holder.user_version().unwrap(), 2);
    assert!(!holder.table_names().unwrap().contains(&"x".to_string()));
}

#[test]
fn concurrent_migrators_apply_each_step_once() {
    use std::sync::{Arc, Barrier};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    drop(db(&path));
    let barrier = Arc::new(Barrier::new(2));
    let workers: Vec<_> = (0..2)
        .map(|_| {
            let path = path.clone();
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                let hook = Arc::new(move |_: &Connection| {
                    barrier.wait();
                    Ok(())
                });
                let opts = SqliteOptions {
                    enable_wal: false,
                    after_open: Some(hook),
                    ..SqliteOptions::default()
                };
                Migrator::open_and_migrate(
                    &path,
                    &opts,
                    1,
                    &[Migration {
                        from_version: 0,
                        to_version: 1,
                        apply: migrate,
                    }],
                    CancellationToken::new(),
                )
                .map(|(_, report)| report)
            })
        })
        .collect();
    let reports: Vec<_> = workers
        .into_iter()
        .map(|w| w.join().unwrap().unwrap())
        .collect();
    assert_eq!(reports.iter().map(|r| r.applied_steps).sum::<usize>(), 1);
    assert!(reports.iter().all(|r| r.final_version == 1));
}

#[test]
fn missing_migration_leaves_generation_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let mut db = db(&path);
    assert!(matches!(
        Migrator::migrate(&mut db, 1, &[]),
        Err(SqlitexError::UnmigratableSchemaVersion { found: 0, .. })
    ));
    assert_eq!(db.user_version().unwrap(), 0);
}

#[cfg(unix)]
#[test]
fn immutable_fallback_checks_generation_and_denies_existing_wal() {
    use std::os::unix::fs::PermissionsExt;
    struct Restore(std::path::PathBuf);
    impl Drop for Restore {
        fn drop(&mut self) {
            let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let _restore = Restore(base.clone());
    let path = base.join("db");
    let c = Connection::open(&path).unwrap();
    c.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE t(v); INSERT INTO t VALUES(42); PRAGMA user_version=2;")
        .unwrap();
    drop(c);
    assert!(!base.join("db-wal").exists());
    fs::set_permissions(&base, fs::Permissions::from_mode(0o555)).unwrap();
    let opts = SqliteOptions {
        max_supported_version: Some(2),
        ..SqliteOptions::read_only_default()
    };
    let result = Database::open(
        &path,
        OpenMode::StrictReadOnlyImmutableFallback,
        &opts,
        CancellationToken::new(),
    );
    let result = result.unwrap();
    assert_eq!(
        result
            .connection()
            .query_row("SELECT v FROM t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        42
    );
    drop(result);
    assert!(!base.join("db-wal").exists());
    assert!(!base.join("db-shm").exists());
    let opts = SqliteOptions {
        max_supported_version: Some(1),
        ..opts
    };
    assert!(matches!(
        Database::open(
            &path,
            OpenMode::StrictReadOnlyImmutableFallback,
            &opts,
            CancellationToken::new()
        ),
        Err(SqlitexError::FutureSchemaVersion {
            found: 2,
            max_supported: 1
        })
    ));
    fs::set_permissions(&base, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(base.join("db-wal"), b"unavailable sidecar").unwrap();
    fs::set_permissions(&base, fs::Permissions::from_mode(0o555)).unwrap();
    let opts = SqliteOptions {
        max_supported_version: Some(2),
        ..opts
    };
    assert!(
        Database::open(
            &path,
            OpenMode::StrictReadOnlyImmutableFallback,
            &opts,
            CancellationToken::new()
        )
        .is_err()
    );
    fs::set_permissions(&base, fs::Permissions::from_mode(0o755)).unwrap();
}

#[test]
fn neutral_probe_preserves_existing_temp_table_and_enabled_probes_run() {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("CREATE TEMP TABLE _noko_gen_probe(a INTEGER)")
        .unwrap();
    noko_sqlitex::probe_features(&conn, false, false).unwrap();
    for (jsonb, fts5) in [(true, false), (false, true), (true, true)] {
        assert!(matches!(
            noko_sqlitex::probe_features(&conn, jsonb, fts5),
            Err(SqlitexError::MissingFeature("generated columns"))
        ));
    }
    conn.execute_batch("DROP TABLE temp._noko_gen_probe")
        .unwrap();
    for (jsonb, fts5) in [(true, false), (false, true), (true, true)] {
        noko_sqlitex::probe_features(&conn, jsonb, fts5).unwrap();
    }
}

#[test]
fn neutral_open_preserves_main_and_hot_journal_before_queries() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch("PRAGMA journal_mode=DELETE; CREATE TABLE t(v)")
        .unwrap();
    drop(conn);
    let journal = path.with_file_name("db-journal");
    let main_bytes = fs::read(&path).unwrap();
    let page_size = 4096_usize;
    assert_eq!(main_bytes.len() % page_size, 0);
    let mut journal_bytes = vec![0_u8; 512];
    journal_bytes[..8].copy_from_slice(&[0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7]);
    journal_bytes[8..12].copy_from_slice(&1_u32.to_be_bytes());
    journal_bytes[16..20].copy_from_slice(
        &u32::try_from(main_bytes.len() / page_size)
            .unwrap()
            .to_be_bytes(),
    );
    journal_bytes[20..24].copy_from_slice(&512_u32.to_be_bytes());
    journal_bytes[24..28].copy_from_slice(&4096_u32.to_be_bytes());
    let page = &main_bytes[..page_size];
    let checksum = (0..page_size - 200)
        .rev()
        .step_by(200)
        .fold(0_u32, |sum, offset| {
            sum.wrapping_add(u32::from(page[offset]))
        });
    journal_bytes.extend_from_slice(&1_u32.to_be_bytes());
    journal_bytes.extend_from_slice(page);
    journal_bytes.extend_from_slice(&checksum.to_be_bytes());
    fs::write(&journal, &journal_bytes).unwrap();
    let control = dir.path().join("control");
    let control_journal = dir.path().join("control-journal");
    fs::write(&control, &main_bytes).unwrap();
    fs::write(&control_journal, &journal_bytes).unwrap();
    let control_conn = Connection::open(&control).unwrap();
    control_conn
        .execute_batch("CREATE TEMP TABLE probe(a INT)")
        .unwrap();
    assert!(
        !control_journal.exists(),
        "control journal must trigger recovery"
    );
    drop(control_conn);
    let opts = SqliteOptions {
        enable_wal: false,
        require_jsonb: false,
        require_fts5: false,
        incremental_auto_vacuum_for_new_file: false,
        max_supported_version: None,
        after_open: None,
        ..SqliteOptions::default()
    };
    let opened = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(fs::read(&path).unwrap(), main_bytes);
    assert_eq!(fs::read(&journal).unwrap(), journal_bytes);
    drop(opened);
}

#[test]
fn neutral_probe_succeeds_on_immutable_read_only_connection() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch("CREATE TABLE t(v)").unwrap();
    drop(conn);
    let before = fs::read(&path).unwrap();
    let uri = format!("file:{}?immutable=1", path.display());
    let conn = Connection::open_with_flags(
        uri,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_URI,
    )
    .unwrap();
    noko_sqlitex::probe_features(&conn, false, false).unwrap();
    assert_eq!(fs::read(&path).unwrap(), before);
}

#[test]
fn immutable_read_only_preserves_clean_wal_and_rejects_missing() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db with # space");
    let conn = Connection::open(&path).unwrap();
    conn.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE t(v); INSERT INTO t VALUES(42); PRAGMA user_version=7;")
        .unwrap();
    drop(conn);
    let before = fs::read(&path).unwrap();
    let opts = SqliteOptions::read_only_default();
    let opened = Database::open(
        &path,
        OpenMode::ImmutableReadOnly,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(opened.user_version().unwrap(), 7);
    assert_eq!(
        opened
            .connection()
            .query_row("SELECT v FROM t", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        42
    );
    assert!(
        opened
            .connection()
            .execute("INSERT INTO t VALUES(3)", [])
            .is_err()
    );
    drop(opened);
    assert_eq!(fs::read(&path).unwrap(), before);
    assert!(!dir.path().join("db with # space-wal").exists());
    assert!(!dir.path().join("db with # space-shm").exists());
    let missing = dir.path().join("missing");
    assert!(
        Database::open(
            &missing,
            OpenMode::ImmutableReadOnly,
            &opts,
            CancellationToken::new()
        )
        .is_err()
    );
    assert!(!missing.exists());
}

#[cfg(unix)]
#[test]
fn immutable_read_only_rejects_symlink() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    drop(Connection::open(&path).unwrap());
    let link = dir.path().canonicalize().unwrap().join("link");
    std::os::unix::fs::symlink(&path, &link).unwrap();
    assert!(matches!(
        Database::open(
            &link,
            OpenMode::ImmutableReadOnly,
            &SqliteOptions::read_only_default(),
            CancellationToken::new()
        ),
        Err(SqlitexError::SymlinkRejected(_))
    ));
}

#[cfg(target_os = "linux")]
#[test]
fn immutable_read_only_accepts_non_utf8_path() {
    use std::os::unix::ffi::OsStringExt;
    let dir = tempfile::tempdir().unwrap();
    let original = dir.path().join("original");
    let conn = Connection::open(&original).unwrap();
    conn.execute_batch("CREATE TABLE t(v); INSERT INTO t VALUES(42)")
        .unwrap();
    drop(conn);
    let path = dir
        .path()
        .join(std::ffi::OsString::from_vec(vec![b'd', b'b', 0xff]));
    fs::rename(original, &path).unwrap();
    let db = Database::open(
        &path,
        OpenMode::ImmutableReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(
        db.connection()
            .query_row("SELECT v FROM t", [], |row| row.get::<_, i64>(0))
            .unwrap(),
        42
    );
}

#[test]
fn open_and_drop_do_not_block() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let start = Instant::now();
    for _ in 0..200 {
        drop(db(&path));
    }
    assert!(start.elapsed() < Duration::from_secs(5));
}

#[test]
fn cancel_during_commit_path_still_rolls_back_cleanly() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let token = CancellationToken::new();
    let mut db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    db.connection().execute_batch("CREATE TABLE t(v)").unwrap();
    let result: Result<(), SqlitexError> =
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.execute("INSERT INTO t VALUES(1)", [])?;
            token.cancel();
            Ok(())
        });
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
    let fresh = Connection::open(&path).unwrap();
    assert_eq!(
        fresh
            .query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    let raw = db.connection().query_row("WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<1000000000) SELECT sum(x) FROM n", [], |r| r.get::<_, i64>(0));
    assert!(matches!(
        SqlitexError::from(raw.unwrap_err()),
        SqlitexError::Cancelled
    ));
}

#[test]
fn txn_prepare_cached_reuses_and_honors_cancel() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let mut db = Database::open(
        &dir.path().canonicalize().unwrap().join("db"),
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap();
    let result: Result<(), SqlitexError> =
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            for _ in 0..2 {
                let mut statement = tx.prepare_cached("SELECT 1")?;
                assert_eq!(statement.query_row([], |row| row.get::<_, i64>(0))?, 1);
            }
            token.cancel();
            assert!(matches!(
                tx.prepare_cached("SELECT 1"),
                Err(SqlitexError::Cancelled)
            ));
            Ok(())
        });
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
}

#[test]
fn verify_features_caches_success_but_probe_features_does_not() {
    let clean = Connection::open_in_memory().unwrap();
    noko_sqlitex::verify_features(&clean, true, true).unwrap();
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("CREATE TEMP TABLE _noko_gen_probe(a INTEGER)")
        .unwrap();
    noko_sqlitex::verify_features(&conn, true, true).unwrap();
    assert!(matches!(
        noko_sqlitex::probe_features(&conn, true, true),
        Err(SqlitexError::MissingFeature("generated columns"))
    ));
    noko_sqlitex::verify_features(&conn, false, false).unwrap();
}
