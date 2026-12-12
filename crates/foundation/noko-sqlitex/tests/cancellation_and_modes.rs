//! Event-driven cancellation, read-only fail-closed, and WAL durability level.
use noko_sqlitex::{Database, OpenMode, SqliteOptions, SqlitexError, TransactionBehavior};
use rusqlite::Connection;
use std::{path::Path, thread, time::Duration};
use tokio_util::sync::CancellationToken;

const LONG_QUERY: &str = "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<50000000) SELECT sum(x) FROM n";

fn open(path: &Path, token: &CancellationToken) -> Database {
    Database::open(
        path,
        OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        token.clone(),
    )
    .unwrap()
}

fn long_query(conn: &Connection) -> Result<i64, SqlitexError> {
    conn.query_row(LONG_QUERY, [], |row| row.get(0))
        .map_err(SqlitexError::from)
}

fn cancel_later(token: &CancellationToken) -> thread::JoinHandle<()> {
    let token = token.clone();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(50));
        token.cancel();
    })
}

#[test]
fn database_remains_send() {
    fn assert_send<T: Send>() {}
    assert_send::<Database>();
}

#[test]
fn cancel_interrupts_synchronously_and_only_once() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let db = open(&dir.path().canonicalize().unwrap().join("db"), &token);
    assert!(!db.connection().is_interrupted());
    token.cancel();
    assert!(db.connection().is_interrupted());
    // Starting a statement on an idle connection clears the flag. A repeating
    // watcher would raise it again.
    db.connection().execute_batch("SELECT 1").unwrap();
    thread::sleep(Duration::from_millis(60));
    assert!(!db.connection().is_interrupted());
}

#[test]
fn statements_started_after_cancellation_are_aborted() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let db = open(&dir.path().canonicalize().unwrap().join("db"), &token);
    let mut prepared = db.connection().prepare(LONG_QUERY).unwrap();
    token.cancel();
    db.connection().execute_batch("SELECT 1").unwrap();
    let result = prepared
        .query_row([], |row| row.get::<_, i64>(0))
        .map_err(SqlitexError::from);
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
    db.connection().execute_batch("SELECT 1").unwrap();
    assert!(matches!(
        long_query(db.connection()),
        Err(SqlitexError::Cancelled)
    ));
}

#[tokio::test(flavor = "current_thread")]
async fn cancellation_fires_while_the_only_runtime_thread_is_blocked() {
    let dir = tempfile::tempdir().unwrap();
    let token = CancellationToken::new();
    let db = open(&dir.path().canonicalize().unwrap().join("db"), &token);
    let canceller = cancel_later(&token);
    let result = long_query(db.connection());
    canceller.join().unwrap();
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
}

#[test]
fn parent_token_cancels_every_database_opened_with_a_child() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let parent = CancellationToken::new();
    let first = open(&base.join("first"), &parent.child_token());
    let second = open(&base.join("second"), &parent.child_token());
    drop(open(&base.join("dropped"), &parent));
    parent.cancel();
    assert!(first.connection().is_interrupted());
    assert!(second.connection().is_interrupted());
}

#[test]
fn cancelled_transaction_with_large_write_rolls_back_cleanly() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("db");
    let token = CancellationToken::new();
    let mut db = open(&path, &token);
    db.connection().execute_batch("CREATE TABLE t(v)").unwrap();
    let result: Result<(), SqlitexError> =
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.execute(
                "WITH RECURSIVE n(x) AS (VALUES(0) UNION ALL SELECT x+1 FROM n WHERE x<5000) INSERT INTO t SELECT x FROM n",
                [],
            )?;
            token.cancel();
            Ok(())
        });
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
    assert!(db.connection().is_autocommit());
    drop(db);
    let conn = Connection::open(&path).unwrap();
    let count: i64 = conn
        .query_row("SELECT count(*) FROM t", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 0);
}

fn synchronous_level(db: &Database) -> i64 {
    db.connection()
        .query_row("PRAGMA synchronous", [], |row| row.get(0))
        .unwrap()
}

#[test]
fn wal_uses_synchronous_normal_and_other_modes_keep_the_default() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let wal = open(&base.join("wal"), &CancellationToken::new());
    assert_eq!(wal.journal_mode().unwrap(), "wal");
    assert_eq!(synchronous_level(&wal), 1);
    let rollback = Database::open(
        &base.join("rollback"),
        OpenMode::ReadWriteCreate,
        &SqliteOptions {
            enable_wal: false,
            ..SqliteOptions::default()
        },
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(synchronous_level(&rollback), 2);
}

#[test]
fn read_only_rejects_writes_and_missing_files() {
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let path = base.join("db");
    Connection::open(&path)
        .unwrap()
        .execute_batch("CREATE TABLE t(v)")
        .unwrap();
    let opts = SqliteOptions::read_only_default();
    let db = Database::open(&path, OpenMode::ReadOnly, &opts, CancellationToken::new()).unwrap();
    assert!(
        db.connection()
            .execute("INSERT INTO t VALUES(1)", [])
            .is_err()
    );
    let missing = base.join("missing");
    assert!(
        Database::open(
            &missing,
            OpenMode::ReadOnly,
            &opts,
            CancellationToken::new()
        )
        .is_err()
    );
    assert!(!missing.exists());
}

#[cfg(unix)]
#[test]
fn read_only_never_upgrades_to_read_write_when_it_cannot_open() {
    use std::{fs, os::unix::fs::PermissionsExt};
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let path = base.join("db");
    Connection::open(&path)
        .unwrap()
        .execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE t(v)")
        .unwrap();
    // An inaccessible WAL sidecar makes the read-only schema read fail with
    // CannotOpen, while a lazy read-write open of the main file would succeed.
    let wal = base.join("db-wal");
    fs::write(&wal, b"inaccessible").unwrap();
    fs::set_permissions(&wal, fs::Permissions::from_mode(0o000)).unwrap();
    // Skip feature probes, which would read the schema again and hide an
    // upgraded connection behind a second error.
    let opts = SqliteOptions {
        require_jsonb: false,
        require_fts5: false,
        ..SqliteOptions::read_only_default()
    };
    for mode in [OpenMode::ReadOnly, OpenMode::StrictReadOnly] {
        let result = Database::open(&path, mode, &opts, CancellationToken::new());
        let error = result.err();
        assert!(
            matches!(
                &error,
                Some(SqlitexError::Sqlite(rusqlite::Error::SqliteFailure(failure, _)))
                    if failure.code == rusqlite::ErrorCode::CannotOpen
            ),
            "{mode:?}: {error:?}"
        );
    }
}

#[test]
fn read_write_existing_never_creates_missing_paths() {
    let dir = tempfile::tempdir().unwrap();
    for path in [dir.path().join("missing"), dir.path().join("absent/db")] {
        let result = Database::open(
            &path,
            OpenMode::ReadWriteExisting,
            &SqliteOptions::default(),
            CancellationToken::new(),
        );
        assert!(
            matches!(result, Err(SqlitexError::Io(ref e)) if e.kind() == std::io::ErrorKind::NotFound)
        );
        assert!(!path.exists());
        for suffix in ["-wal", "-shm", "-journal"] {
            assert!(!std::path::PathBuf::from(format!("{}{suffix}", path.display())).exists());
        }
    }
    assert!(!dir.path().join("absent").exists());
}

#[test]
fn read_write_existing_opens_existing_database_writable() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    Connection::open(&path)
        .unwrap()
        .execute_batch("CREATE TABLE t(v)")
        .unwrap();
    let db = Database::open(
        &path,
        OpenMode::ReadWriteExisting,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute("INSERT INTO t VALUES (1)", [])
        .unwrap();
    assert_eq!(
        db.connection()
            .query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[cfg(unix)]
#[test]
fn read_write_existing_rejects_symlinks_with_nofollow() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db");
    Connection::open(&path).unwrap();
    let link = dir.path().join("link");
    std::os::unix::fs::symlink(&path, &link).unwrap();
    assert!(matches!(
        Database::open(
            &link,
            OpenMode::ReadWriteExisting,
            &SqliteOptions::default(),
            CancellationToken::new()
        ),
        Err(SqlitexError::SymlinkRejected(_))
    ));
}
