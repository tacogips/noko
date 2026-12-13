use noko_sqlitex::turso::{Database, SqliteOptions, SqlitexError};
use tokio_util::sync::CancellationToken;

#[tokio::test(flavor = "current_thread")]
async fn recursive_statement_cancels_on_current_thread_runtime() {
    let opts = SqliteOptions {
        enable_wal: false,
        multiprocess_wal: false,
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let token = CancellationToken::new();
    let db = Database::open_in_memory(&opts, token.clone()).unwrap();
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        token.cancel();
    });
    let result: Result<i64, _> = db.connection().query_row("WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<100000000) SELECT sum(x) FROM n", (), |row| row.get(0));
    worker.join().unwrap();
    assert!(matches!(result, Err(SqlitexError::Cancelled)));
}

#[test]
fn incompatible_wal_and_vacuum_options_are_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let opts = SqliteOptions {
        enable_vacuum: true,
        multiprocess_wal: true,
        ..SqliteOptions::default()
    };
    assert!(matches!(
        Database::open(
            &dir.path().join("data.db"),
            noko_sqlitex::turso::OpenMode::ReadWriteCreate,
            &opts,
            CancellationToken::new()
        ),
        Err(SqlitexError::InvalidOptions(_))
    ));
    assert!(!dir.path().join("data.db").exists());
}

#[test]
fn subprocess_busy_cancellation_helper() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_BUSY_DB") else {
        return;
    };
    let mode = std::env::var("NOKO_TURSO_TEST_BUSY_MODE").unwrap_or_else(|_| "cancel".into());
    let timeout = if mode == "busy" {
        std::time::Duration::ZERO
    } else {
        std::time::Duration::from_secs(5)
    };
    let opts = SqliteOptions {
        require_jsonb: false,
        busy_timeout: timeout,
        ..SqliteOptions::default()
    };
    let token = CancellationToken::new();
    let db = Database::open(
        std::path::Path::new(&path),
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &opts,
        token.clone(),
    )
    .unwrap();
    let ready = std::path::Path::new(&path).with_extension("ready");
    let start = std::path::Path::new(&path).with_extension("start");
    std::fs::write(ready, []).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while !start.exists() {
        assert!(
            std::time::Instant::now() < deadline,
            "parent did not start writer"
        );
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    let worker = (mode == "cancel").then(|| {
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(100));
            token.cancel();
        })
    });
    let result = db.connection().execute_batch("BEGIN IMMEDIATE");
    if let Some(worker) = worker {
        worker.join().unwrap();
    }
    match mode.as_str() {
        "cancel" => assert!(
            matches!(result, Err(SqlitexError::Cancelled)),
            "unexpected cancel result: {result:?}"
        ),
        "busy" => assert!(
            matches!(result, Err(SqlitexError::Busy)),
            "unexpected busy result: {result:?}"
        ),
        "wait" => {
            result.unwrap();
            db.connection()
                .execute_batch("INSERT INTO t VALUES (2); COMMIT")
                .unwrap();
        }
        _ => panic!("invalid child mode"),
    }
}

#[test]
fn multiprocess_busy_wait_returns_cancelled() {
    if std::env::var_os("NOKO_TURSO_TEST_BUSY_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("live.db");
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        &path,
        noko_sqlitex::turso::OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE t (v INTEGER)")
        .unwrap();
    let mut child = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("subprocess_busy_cancellation_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_BUSY_DB", &path)
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while !path.with_extension("ready").exists() {
        if let Some(status) = child.try_wait().unwrap() {
            panic!("child exited before ready: {status}");
        }
        if std::time::Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("child did not open database");
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    db.connection()
        .execute_batch("BEGIN IMMEDIATE; INSERT INTO t VALUES (1)")
        .unwrap();
    std::fs::write(path.with_extension("start"), []).unwrap();
    let status = child.wait().unwrap();
    db.connection().execute_batch("ROLLBACK").unwrap();
    assert!(status.success());
}

#[test]
fn multiprocess_busy_timeout_and_waiting_commit() {
    if std::env::var_os("NOKO_TURSO_TEST_BUSY_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("live.db");
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        &path,
        noko_sqlitex::turso::OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE t (v INTEGER)")
        .unwrap();
    for mode in ["busy", "wait"] {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .arg("--exact")
            .arg("subprocess_busy_cancellation_helper")
            .arg("--nocapture")
            .env("NOKO_TURSO_TEST_BUSY_DB", &path)
            .env("NOKO_TURSO_TEST_BUSY_MODE", mode)
            .spawn()
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while !path.with_extension("ready").exists() {
            if let Some(status) = child.try_wait().unwrap() {
                panic!("child exited before ready: {status}");
            }
            if std::time::Instant::now() >= deadline {
                child.kill().unwrap();
                child.wait().unwrap();
                panic!("child did not open database");
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        db.connection()
            .execute_batch("BEGIN IMMEDIATE; INSERT INTO t VALUES (1)")
            .unwrap();
        std::fs::write(path.with_extension("start"), []).unwrap();
        if mode == "wait" {
            std::thread::sleep(std::time::Duration::from_millis(200));
            db.connection().execute_batch("COMMIT").unwrap();
        }
        let status = child.wait().unwrap();
        if mode == "busy" {
            db.connection().execute_batch("ROLLBACK").unwrap();
        }
        assert!(status.success());
        std::fs::remove_file(path.with_extension("ready")).unwrap();
        std::fs::remove_file(path.with_extension("start")).unwrap();
    }
    assert_eq!(
        db.connection()
            .query_row("SELECT count(*) FROM t", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn subprocess_schema_update_helper() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_SCHEMA_DB") else {
        return;
    };
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        std::path::Path::new(&path),
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE child_table(v INTEGER); INSERT INTO child_table VALUES(8)")
        .unwrap();
}

#[test]
fn multiprocess_schema_update_is_visible_to_existing_connection() {
    if std::env::var_os("NOKO_TURSO_TEST_SCHEMA_DB").is_some() {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("schema.db");
    let opts = SqliteOptions {
        require_jsonb: false,
        ..SqliteOptions::default()
    };
    let db = Database::open(
        &path,
        noko_sqlitex::turso::OpenMode::ReadWriteCreate,
        &opts,
        CancellationToken::new(),
    )
    .unwrap();
    db.connection()
        .execute_batch("CREATE TABLE parent_table(v INTEGER)")
        .unwrap();
    assert_eq!(
        db.connection()
            .query_row("SELECT count(*) FROM parent_table", (), |row| row
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("subprocess_schema_update_helper")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_SCHEMA_DB", &path)
        .status()
        .unwrap();
    assert!(status.success());
    assert_eq!(
        db.connection()
            .query_row("SELECT v FROM child_table", (), |row| row.get::<_, i64>(0))
            .unwrap(),
        8
    );
}

#[test]
fn wal_uses_synchronous_normal_and_other_modes_keep_the_default() {
    let dir = tempfile::tempdir().unwrap();
    for (wal, expected) in [(true, 1_i64), (false, 2_i64)] {
        let opts = SqliteOptions {
            enable_wal: wal,
            multiprocess_wal: wal,
            ..SqliteOptions::default()
        };
        let db = Database::open(
            &dir.path().join(if wal { "wal.db" } else { "plain.db" }),
            noko_sqlitex::turso::OpenMode::ReadWriteCreate,
            &opts,
            CancellationToken::new(),
        )
        .unwrap();
        if wal {
            assert_eq!(db.journal_mode().unwrap(), "wal");
        }
        let level: i64 = db
            .connection()
            .query_row("PRAGMA synchronous", (), |row| row.get(0))
            .unwrap();
        assert_eq!(level, expected);
    }
}

#[test]
fn subprocess_exclusive_vacuum_open_reports_locked() {
    let Some(path) = std::env::var_os("NOKO_TURSO_TEST_EXCLUSIVE_DB") else {
        return;
    };
    let opts = SqliteOptions {
        enable_vacuum: true,
        wait_for_locks: false,
        multiprocess_wal: false,
        ..SqliteOptions::default()
    };
    let result = Database::open(
        std::path::Path::new(&path),
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &opts,
        CancellationToken::new(),
    );
    match result {
        Err(error) => {
            assert!(
                matches!(error, SqlitexError::Locked),
                "unexpected error: {error:?}"
            );
            assert!(error.is_busy());
        }
        Ok(_) => panic!("exclusive open unexpectedly succeeded"),
    }
}

#[test]
fn multiprocess_exclusive_vacuum_open_reports_locked() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("exclusive.db");
    let db = Database::open(
        &path,
        noko_sqlitex::turso::OpenMode::ReadWriteCreate,
        &SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap();
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("subprocess_exclusive_vacuum_open_reports_locked")
        .arg("--nocapture")
        .env("NOKO_TURSO_TEST_EXCLUSIVE_DB", &path)
        .status()
        .unwrap();
    assert!(status.success());
    drop(db);
}
