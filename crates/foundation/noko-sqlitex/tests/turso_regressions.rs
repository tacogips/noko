use noko_sqlitex::turso::{Database, OptionalExtension, SqlValue, SqliteOptions, params};
use tokio_util::sync::CancellationToken;

fn memory_options() -> SqliteOptions {
    SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        require_jsonb: false,
        ..SqliteOptions::default()
    }
}

#[test]
fn facade_preserves_blob_storage_and_json_subtype() {
    let db = Database::open_in_memory(&memory_options(), CancellationToken::new()).unwrap();
    let conn = db.connection();
    let kind: String = conn
        .query_row(
            "SELECT typeof(?1)",
            params![SqlValue::Blob(vec![])],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(kind, "blob");
    let raw: String = conn
        .query_row(
            "SELECT json_group_array(d) FROM (SELECT json_object('k', 1) AS d)",
            (),
            |row| row.get(0),
        )
        .unwrap();
    let explicit: String = conn
        .query_row(
            "SELECT json_group_array(json(d)) FROM (SELECT json_object('k', 1) AS d)",
            (),
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&raw).unwrap(),
        serde_json::json!(["{\"k\":1}"])
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&explicit).unwrap(),
        serde_json::json!([{ "k": 1 }])
    );
    let absent: Option<i64> = conn
        .query_row("SELECT 1 WHERE 0", (), |row| row.get(0))
        .optional()
        .unwrap();
    assert_eq!(absent, None);
}

#[test]
fn idle_cancelled_connection_rejects_queries() {
    let cancel = CancellationToken::new();
    let db = Database::open_in_memory(&memory_options(), cancel.clone()).unwrap();
    cancel.cancel();
    assert!(db.connection().is_interrupted());
    assert!(matches!(
        db.connection().execute("SELECT 1", ()),
        Err(noko_sqlitex::turso::SqlitexError::Cancelled)
    ));
}

#[test]
fn direct_snapshots_are_isolated_and_reject_corrupt_wal() {
    let dir = tempfile::tempdir().unwrap();
    let fixture = |name: &str, version: u32| {
        let path = dir.path().join(name);
        let conn = rusqlite::Connection::open(&path).unwrap();
        conn.pragma_update(None, "user_version", version).unwrap();
        conn.execute_batch("CREATE TABLE sample (id INTEGER)")
            .unwrap();
        drop(conn);
        std::fs::read(path).unwrap()
    };
    let first = fixture("a.db", 11);
    let second = fixture("b.db", 22);
    let a = Database::open_memory_readonly_snapshot(
        first.clone(),
        None,
        &memory_options(),
        CancellationToken::new(),
    )
    .unwrap();
    let b = Database::open_memory_readonly_snapshot(
        second,
        None,
        &memory_options(),
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(a.user_version().unwrap(), 11);
    assert_eq!(b.user_version().unwrap(), 22);
    assert!(matches!(
        Database::open_memory_readonly_snapshot(
            first,
            Some(vec![0; 32]),
            &memory_options(),
            CancellationToken::new()
        ),
        Err(noko_sqlitex::turso::SqlitexError::CantOpen(_))
    ));
}

#[test]
fn execute_batch_reports_inflight_cancellation() {
    let cancel = CancellationToken::new();
    let db = Database::open_in_memory(&memory_options(), cancel.clone()).unwrap();
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        cancel.cancel();
    });
    let result = db.connection().execute_batch("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n;");
    worker.join().unwrap();
    assert!(matches!(
        result,
        Err(noko_sqlitex::turso::SqlitexError::Cancelled)
    ));
}

#[test]
fn custom_io_supports_writable_open_and_rejects_unsafe_preflight() {
    use noko_sqlitex::turso::{OpenMode, SqlitexError, core::MemoryIO};
    use std::sync::Arc;

    let io = Arc::new(MemoryIO::new());
    let db = Database::open_with_io(
        io.clone(),
        "cache.db",
        OpenMode::ReadWriteCreate,
        &memory_options(),
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE t (v INTEGER); INSERT INTO t VALUES (9);")
        .unwrap();
    let value: i64 = db
        .connection()
        .query_row("SELECT v FROM t", (), |row| row.get(0))
        .unwrap();
    assert_eq!(value, 9);
    let opts = SqliteOptions {
        max_supported_version: Some(1),
        ..memory_options()
    };
    assert!(matches!(
        Database::open_with_io(
            io,
            "cache.db",
            OpenMode::ReadWriteExisting,
            &opts,
            CancellationToken::new()
        ),
        Err(SqlitexError::InvalidOptions(_))
    ));
}

#[test]
fn migration_and_rollback_preserve_transaction_boundaries() {
    use noko_sqlitex::turso::{Migration, Migrator, SqlitexError, Txn};
    fn create(tx: &mut Txn<'_>) -> Result<(), SqlitexError> {
        tx.execute_batch("CREATE TABLE data(v INTEGER); INSERT INTO data VALUES (1)")
    }
    let mut db = Database::open_in_memory(&memory_options(), CancellationToken::new()).unwrap();
    let migration = Migration {
        from_version: 0,
        to_version: 1,
        apply: create,
    };
    let report = Migrator::migrate(&mut db, 1, &[migration]).unwrap();
    assert_eq!(
        (
            report.initial_version,
            report.final_version,
            report.applied_steps
        ),
        (0, 1, 1)
    );
    assert_eq!(db.user_version().unwrap(), 1);
    {
        let tx = db.connection_mut().transaction().unwrap();
        tx.execute("INSERT INTO data VALUES (2)", ()).unwrap();
    }
    assert_eq!(
        db.connection()
            .query_row("SELECT count(*) FROM data", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn default_file_options_probe_jsonb_and_readonly_preserves_live_files() {
    use noko_sqlitex::turso::{OpenMode, probe_features, probe_wal, verify_features};

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("default.db");
    let writable = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap();
    let conn = writable.connection();
    conn.execute_batch("CREATE TABLE sample(v INTEGER); INSERT INTO sample VALUES (42)")
        .unwrap();
    probe_features(conn, false).unwrap();
    probe_features(conn, true).unwrap();
    verify_features(conn, false).unwrap();
    verify_features(conn, true).unwrap();
    probe_wal(conn).unwrap();
    assert_eq!(writable.journal_mode().unwrap().to_ascii_lowercase(), "wal");

    let files = || {
        let mut entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| {
                let entry = entry.unwrap();
                (entry.file_name(), std::fs::read(entry.path()).unwrap())
            })
            .collect();
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        entries
    };
    let before = files();
    let readonly = Database::open(
        &path,
        OpenMode::ReadOnly,
        &SqliteOptions::read_only_default(),
        CancellationToken::new(),
    )
    .unwrap();
    let conn = readonly.connection();
    probe_features(conn, false).unwrap();
    probe_features(conn, true).unwrap();
    verify_features(conn, false).unwrap();
    verify_features(conn, true).unwrap();
    assert_eq!(
        conn.query_row("SELECT v FROM sample", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        42
    );
    drop(readonly);
    assert_eq!(files(), before);
}

#[test]
fn database_list_reports_canonical_utf8_file_path() {
    use noko_sqlitex::turso::OpenMode;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("database.db");
    let db = Database::open(
        &path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap();
    let actual: String = db
        .connection()
        .query_row("PRAGMA database_list", (), |row| row.get(2))
        .unwrap();
    assert_eq!(
        std::path::Path::new(&actual).canonicalize().unwrap(),
        path.canonicalize().unwrap()
    );
}

/// Cross-process `fcntl` lock preservation (D41 architect decision 2026-12-14,
/// inode open gate): no same-process open may release the whole-file lock a live
/// writable non-multiprocess database holds. Each assertion re-executes this test
/// binary as a child process that attempts a competing writable open.
#[cfg(unix)]
mod lock_preservation {
    use noko_sqlitex::turso::{Database, OpenMode, SqliteOptions, SqlitexError};
    use std::path::Path;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Barrier};
    use tokio_util::sync::CancellationToken;

    const CHILD_DB: &str = "NOKO_TURSO_LOCK_CHILD_DB";
    const CHILD_EXPECT: &str = "NOKO_TURSO_LOCK_CHILD_EXPECT";

    fn writable(multiprocess_wal: bool) -> SqliteOptions {
        SqliteOptions {
            multiprocess_wal,
            require_jsonb: false,
            ..SqliteOptions::default()
        }
    }

    fn read_only() -> SqliteOptions {
        SqliteOptions {
            require_jsonb: false,
            ..SqliteOptions::read_only_default()
        }
    }

    fn open(path: &Path, mode: OpenMode, opts: &SqliteOptions) -> Result<Database, SqlitexError> {
        Database::open(path, mode, opts, CancellationToken::new())
    }

    #[test]
    fn lock_probe_child_helper() {
        let Some(path) = std::env::var_os(CHILD_DB) else {
            return;
        };
        let expect_locked = std::env::var_os(CHILD_EXPECT).is_some_and(|v| v == "locked");
        let opts = SqliteOptions {
            wait_for_locks: false,
            ..writable(false)
        };
        let result = open(Path::new(&path), OpenMode::ReadWriteExisting, &opts);
        match (expect_locked, result) {
            (true, Err(error)) => assert!(error.is_busy(), "unexpected error: {error:?}"),
            (true, Ok(_)) => panic!("competing process acquired the live database lock"),
            (false, result) => drop(result.expect("lock must be free once all handles drop")),
        }
    }

    /// Asserts from a child process whether the database lock is still held.
    fn assert_child(path: &Path, expect_locked: bool, context: &str) {
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("lock_preservation::lock_probe_child_helper")
            .arg("--nocapture")
            .env(CHILD_DB, path)
            .env(CHILD_EXPECT, if expect_locked { "locked" } else { "free" })
            .status()
            .unwrap();
        assert!(
            status.success(),
            "{context}: child expectation locked={expect_locked} failed"
        );
    }

    fn seeded(dir: &Path, name: &str) -> std::path::PathBuf {
        seeded_with_padding(dir, name, 0)
    }

    /// Seeds `t(v) = 1` plus `pad_rows` 64 KiB blobs, checkpointed into the main file.
    /// Padding lengthens every snapshot capture so a concurrent writable open lands
    /// inside one with high probability.
    fn seeded_with_padding(dir: &Path, name: &str, pad_rows: usize) -> std::path::PathBuf {
        let path = dir.join(name);
        let db = open(&path, OpenMode::ReadWriteCreate, &writable(false)).unwrap();
        db.connection()
            .execute_batch(
                "CREATE TABLE t(v INTEGER); INSERT INTO t VALUES (1); CREATE TABLE pad(b BLOB)",
            )
            .unwrap();
        for _ in 0..pad_rows {
            db.connection()
                .execute("INSERT INTO pad VALUES (randomblob(65536))", ())
                .unwrap();
        }
        db.connection()
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |_| Ok(()))
            .unwrap();
        drop(db);
        path
    }

    #[test]
    fn readonly_open_beside_live_writable_preserves_cross_process_lock() {
        if std::env::var_os(CHILD_DB).is_some() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let path = seeded(dir.path(), "live.db");
        let writer = open(&path, OpenMode::ReadWriteExisting, &writable(false)).unwrap();
        assert_child(&path, true, "writer held");
        for mode in [OpenMode::ReadOnly, OpenMode::ImmutableReadOnly] {
            let reader = open(&path, mode, &read_only()).unwrap();
            let value: i64 = reader
                .connection()
                .query_row("SELECT v FROM t", (), |row| row.get(0))
                .unwrap();
            assert_eq!(value, 1);
            assert!(
                reader
                    .connection()
                    .execute("INSERT INTO t VALUES (2)", ())
                    .is_err(),
                "{mode:?} reader must stay read-only"
            );
            assert_child(&path, true, "read-only open beside writer");
            drop(reader);
            assert_child(&path, true, "read-only handle dropped");
        }
        let preflighted = open(
            &path,
            OpenMode::ReadWriteExisting,
            &SqliteOptions {
                max_supported_version: Some(1),
                ..writable(false)
            },
        )
        .unwrap();
        assert_child(&path, true, "same-process writable preflight");
        drop(preflighted);
        assert_child(&path, true, "second writable handle dropped");
        let reader = open(&path, OpenMode::ReadOnly, &read_only()).unwrap();
        drop(writer);
        assert_child(&path, true, "reader keeps the live database open");
        drop(reader);
        assert_child(&path, false, "all handles dropped");
    }

    #[test]
    fn concurrent_capture_and_writable_open_preserve_cross_process_lock() {
        if std::env::var_os(CHILD_DB).is_some() {
            return;
        }
        const ITERATIONS: usize = 12;
        const READERS: usize = 2;
        for iteration in 0..ITERATIONS {
            let dir = tempfile::tempdir().unwrap();
            let path = seeded_with_padding(dir.path(), "race.db", 64);
            let barrier = Arc::new(Barrier::new(READERS + 1));
            let stop = Arc::new(AtomicBool::new(false));
            let after_open = Arc::new(AtomicUsize::new(0));
            let readers: Vec<_> = (0..READERS)
                .map(|_| {
                    let (path, barrier, stop, after_open) = (
                        path.clone(),
                        Arc::clone(&barrier),
                        Arc::clone(&stop),
                        Arc::clone(&after_open),
                    );
                    std::thread::spawn(move || {
                        barrier.wait();
                        let mut opens = 0_usize;
                        while !stop.load(Ordering::Acquire) && opens < 500 {
                            let reader = open(&path, OpenMode::ReadOnly, &read_only())
                                .expect("read-only open during race");
                            let value: i64 = reader
                                .connection()
                                .query_row("SELECT v FROM t", (), |row| row.get(0))
                                .unwrap();
                            assert_eq!(value, 1);
                            drop(reader);
                            opens += 1;
                            after_open.fetch_add(1, Ordering::AcqRel);
                        }
                    })
                })
                .collect();
            barrier.wait();
            let writer = open(&path, OpenMode::ReadWriteExisting, &writable(false)).unwrap();
            let seen = after_open.load(Ordering::Acquire);
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while after_open.load(Ordering::Acquire) < seen + 2 * READERS
                && std::time::Instant::now() < deadline
            {
                std::thread::yield_now();
            }
            stop.store(true, Ordering::Release);
            for reader in readers {
                reader.join().expect("reader thread");
            }
            assert_child(
                &path,
                true,
                &format!("race iteration {iteration}: writer held after concurrent captures"),
            );
            drop(writer);
        }
    }

    #[test]
    fn same_process_reopen_shares_registry_and_reports_canonical_path() {
        if std::env::var_os(CHILD_DB).is_some() {
            return;
        }
        for multiprocess_wal in [true, false] {
            for max in [None, Some(1)] {
                let dir = tempfile::tempdir().unwrap();
                let path = dir.path().canonicalize().unwrap().join("shared.db");
                let opts = SqliteOptions {
                    max_supported_version: max,
                    ..writable(multiprocess_wal)
                };
                let first = open(&path, OpenMode::ReadWriteCreate, &opts).unwrap();
                first
                    .connection()
                    .execute_batch("CREATE TABLE t(v INTEGER)")
                    .unwrap();
                if !multiprocess_wal {
                    assert_child(&path, true, "first handle held");
                }
                let second = open(&path, OpenMode::ReadWriteExisting, &opts).unwrap();
                second
                    .connection()
                    .execute("INSERT INTO t VALUES (5)", ())
                    .unwrap();
                let value: i64 = first
                    .connection()
                    .query_row("SELECT v FROM t", (), |row| row.get(0))
                    .unwrap();
                assert_eq!(value, 5);
                let listed: String = second
                    .connection()
                    .query_row("PRAGMA database_list", (), |row| row.get(2))
                    .unwrap();
                assert_eq!(Path::new(&listed), path);
                if !multiprocess_wal {
                    assert_child(&path, true, "after same-process reopen");
                }
                drop(second);
                if !multiprocess_wal {
                    assert_child(&path, true, "first handle outlives second");
                    drop(first);
                    assert_child(&path, false, "all handles dropped");
                }
            }
        }
    }

    #[test]
    fn cached_symlink_open_preserves_victim_cross_process_lock() {
        if std::env::var_os(CHILD_DB).is_some() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let victim = seeded(dir.path(), "victim.db");
        let link = dir.path().join("link.db");
        let writer = open(&victim, OpenMode::ReadWriteExisting, &writable(false)).unwrap();
        std::os::unix::fs::symlink(&victim, &link).unwrap();
        let before = std::fs::read(&victim).unwrap();
        for mode in [OpenMode::ReadWriteCreate, OpenMode::ReadOnly] {
            let opts = if mode == OpenMode::ReadOnly {
                read_only()
            } else {
                writable(false)
            };
            assert!(matches!(
                open(&link, mode, &opts),
                Err(SqlitexError::SymlinkRejected(path)) if path == link
            ));
            assert_child(&victim, true, "rejected symlink open targeting the victim");
        }
        assert_eq!(std::fs::read(&victim).unwrap(), before);
        drop(writer);
        assert_child(&victim, false, "victim handle dropped");
    }

    /// Header admission on a live inode is skipped: the hook never runs and no
    /// descriptor is opened or closed, so the live writer keeps its lock. On a
    /// non-live inode the hook runs, and the header descriptor is closed before
    /// Turso takes the lock.
    #[test]
    fn header_admission_on_live_inode_preserves_cross_process_lock() {
        use noko_sqlitex::turso::{HeaderAdmission, StoreHeader};
        if std::env::var_os(CHILD_DB).is_some() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let path = seeded(dir.path(), "live.db");
        let calls = Arc::new(AtomicUsize::new(0));
        let counter = Arc::clone(&calls);
        let admission: HeaderAdmission = Arc::new(move |header: &StoreHeader| {
            counter.fetch_add(1, Ordering::SeqCst);
            header.check_wal_format()
        });
        let admitted = SqliteOptions {
            header_admission: Some(admission),
            ..writable(false)
        };
        let writer = open(&path, OpenMode::ReadWriteExisting, &writable(false)).unwrap();
        assert_child(&path, true, "writer held");
        for mode in [OpenMode::ReadWriteExisting, OpenMode::ReadWriteCreate] {
            let second = open(&path, mode, &admitted).unwrap();
            assert_child(&path, true, "admitted open beside live writer");
            drop(second);
            assert_child(&path, true, "admitted handle dropped");
        }
        assert_eq!(calls.load(Ordering::SeqCst), 0, "live inode skips the hook");
        drop(writer);
        assert_child(&path, false, "all handles dropped");
        let fresh = open(&path, OpenMode::ReadWriteExisting, &admitted).unwrap();
        assert_eq!(
            calls.load(Ordering::SeqCst),
            1,
            "non-live inode runs the hook"
        );
        assert_child(&path, true, "admitted non-live open holds the lock");
        drop(fresh);
        assert_child(&path, false, "admitted handle dropped");
    }
}

/// Writable-open header admission (D41 architect decision 2026-12-14b): an
/// out-of-contract file is refused inside the inode gate before Turso opens it,
/// byte-identical and with no new sidecars.
#[cfg(unix)]
mod header_admission {
    use noko_sqlitex::turso::{
        Database, HeaderAdmission, OpenMode, SqliteOptions, SqlitexError, StoreHeader,
    };
    use std::path::{Path, PathBuf};
    use std::sync::Arc;
    use tokio_util::sync::CancellationToken;

    fn sidecar(path: &Path, suffix: &str) -> PathBuf {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        PathBuf::from(name)
    }

    fn options(admission: Option<HeaderAdmission>) -> SqliteOptions {
        SqliteOptions {
            require_jsonb: false,
            header_admission: admission,
            ..SqliteOptions::default()
        }
    }

    fn wal_format() -> Option<HeaderAdmission> {
        Some(Arc::new(StoreHeader::check_wal_format))
    }

    fn open(path: &Path, mode: OpenMode, opts: &SqliteOptions) -> Result<Database, SqlitexError> {
        Database::open(path, mode, opts, CancellationToken::new())
    }

    /// A checkpointed WAL-format file with `user_version = version` and no sidecars.
    fn checkpointed(dir: &Path, version: i32) -> PathBuf {
        let path = dir.join("store.db");
        let db = open(&path, OpenMode::ReadWriteCreate, &options(None)).unwrap();
        db.connection()
            .execute_batch(&format!(
                "CREATE TABLE t(v INTEGER); INSERT INTO t VALUES (1); PRAGMA user_version = {version}"
            ))
            .unwrap();
        db.connection()
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |_| Ok(()))
            .unwrap();
        db.close().unwrap();
        for suffix in ["-wal", "-tshm", "-shm"] {
            let _ = std::fs::remove_file(sidecar(&path, suffix));
        }
        path
    }

    fn assert_untouched(path: &Path, before: &[u8]) {
        assert_eq!(std::fs::read(path).unwrap(), before);
        for suffix in ["-wal", "-shm", "-tshm"] {
            assert!(
                std::fs::symlink_metadata(sidecar(path, suffix)).is_err(),
                "refusal must not create {suffix}"
            );
        }
    }

    fn assert_refused(result: Result<Database, SqlitexError>, needle: &str) {
        match result {
            Err(SqlitexError::CantOpen(message)) => assert!(
                message.starts_with("refused out-of-contract store file: ")
                    && message.contains(needle),
                "{message}"
            ),
            other => panic!("expected CantOpen refusal, got {:?}", other.err()),
        }
    }

    #[test]
    fn legacy_rollback_header_is_refused_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let path = checkpointed(dir.path(), 3);
        let mut bytes = std::fs::read(&path).unwrap();
        assert_eq!(&bytes[18..20], &[2, 2]);
        bytes[18] = 1;
        bytes[19] = 1;
        std::fs::write(&path, &bytes).unwrap();
        for mode in [OpenMode::ReadWriteExisting, OpenMode::ReadWriteCreate] {
            assert_refused(open(&path, mode, &options(wal_format())), "not WAL");
            assert_untouched(&path, &bytes);
        }
    }

    #[test]
    fn nonempty_or_nonregular_journal_is_refused_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let path = checkpointed(dir.path(), 0);
        let before = std::fs::read(&path).unwrap();
        let journal = sidecar(&path, "-journal");
        std::fs::write(&journal, b"hot journal bytes").unwrap();
        assert_refused(
            open(&path, OpenMode::ReadWriteExisting, &options(wal_format())),
            "rollback journal",
        );
        assert_untouched(&path, &before);
        assert_eq!(std::fs::read(&journal).unwrap(), b"hot journal bytes");
        std::fs::remove_file(&journal).unwrap();
        std::fs::create_dir(&journal).unwrap();
        assert_refused(
            open(&path, OpenMode::ReadWriteExisting, &options(wal_format())),
            "rollback journal",
        );
        assert_untouched(&path, &before);
        std::fs::remove_dir(&journal).unwrap();
        std::fs::write(&journal, b"").unwrap();
        drop(open(&path, OpenMode::ReadWriteCreate, &options(wal_format())).unwrap());
    }

    #[test]
    fn hook_errors_pass_through_and_versions_are_decoded() {
        let dir = tempfile::tempdir().unwrap();
        let path = checkpointed(dir.path(), 10);
        let before = std::fs::read(&path).unwrap();
        let admission: HeaderAdmission = Arc::new(|header: &StoreHeader| {
            header.check_wal_format()?;
            assert!(header.main_file_is_authoritative());
            assert!(!header.schema_empty);
            match u32::try_from(header.user_version) {
                Ok(found) if found <= 9 => Ok(()),
                Ok(found) => Err(SqlitexError::FutureSchemaVersion {
                    found,
                    max_supported: 9,
                }),
                Err(_) => Err(SqlitexError::CantOpen("negative version".into())),
            }
        });
        assert!(matches!(
            open(
                &path,
                OpenMode::ReadWriteExisting,
                &options(Some(admission))
            ),
            Err(SqlitexError::FutureSchemaVersion { found: 10, .. })
        ));
        assert_untouched(&path, &before);
    }

    #[test]
    fn truncated_and_empty_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("short.db");
        std::fs::write(&path, b"SQLite format 3\0short").unwrap();
        let before = std::fs::read(&path).unwrap();
        assert_refused(
            open(&path, OpenMode::ReadWriteExisting, &options(wal_format())),
            "truncated header",
        );
        assert_untouched(&path, &before);
        let empty = dir.path().join("empty.db");
        std::fs::write(&empty, b"").unwrap();
        let rejecting: HeaderAdmission =
            Arc::new(|_: &StoreHeader| panic!("zero-length files are not inspected"));
        drop(open(&empty, OpenMode::ReadWriteCreate, &options(Some(rejecting))).unwrap());
    }
}
