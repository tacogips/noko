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
