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
