//! Compatibility matrix Rows 1-4: WAL defaults, PRAGMA synchronous, write-tx crash recovery,
//! interrupted opens, and PRAGMA journal_mode = DELETE gap.
use crate::support::{
    FaultIo, FaultPlan, checkpoint_truncate, exec, exec_batch, open_db, open_ro_nofollow,
    open_rw_nofollow, query_i64, query_string,
};
use std::fs;
use std::path::Path;
use std::process::Command;
use std::sync::Arc;
use turso::core::{DatabaseOpts, OpenFlags};

/// Matrix Row 1: WAL default & `PRAGMA synchronous` levels.
#[test]
fn wal_default_and_synchronous_levels() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row1.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    assert_eq!(query_string(&conn, "PRAGMA journal_mode").unwrap(), "wal");
    assert_eq!(query_i64(&conn, "PRAGMA synchronous").unwrap(), 2);

    exec(&conn, "PRAGMA synchronous = NORMAL").unwrap();
    assert_eq!(query_i64(&conn, "PRAGMA synchronous").unwrap(), 1);

    exec(&conn, "PRAGMA synchronous = FULL").unwrap();
    assert_eq!(query_i64(&conn, "PRAGMA synchronous").unwrap(), 2);
}

/// Matrix Row 2: WAL write-tx crash recovery (uncommitted rollback & uncheckpointed WAL).
#[test]
fn wal_crash_recovery_uncommitted_and_uncheckpointed() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_ROW2_MODE";
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW2_DB";

    if let (Ok(mode), Ok(path)) = (std::env::var(MODE_ENV), std::env::var(DB_ENV)) {
        let opts = DatabaseOpts::new().with_multiprocess_wal(true);
        let (_db, conn) = open_rw_nofollow(Path::new(&path), opts).unwrap();
        match mode.as_str() {
            "uncommitted" => {
                exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)").unwrap();
                exec(&conn, "INSERT INTO t VALUES (1, 'committed')").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO t VALUES (2, 'uncommitted')").unwrap();
                std::process::abort();
            }
            "uncheckpointed" => {
                exec(&conn, "PRAGMA wal_autocheckpoint = 0").unwrap();
                exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 1..=50 {
                    exec(&conn, &format!("INSERT INTO t VALUES ({i}, 'row-{i}')")).unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                std::process::abort();
            }
            other => panic!("unknown child mode: {other}"),
        }
    }

    let dir = tempfile::tempdir().unwrap();
    // (a) Uncommitted BEGIN IMMEDIATE aborted mid-tx rolls back cleanly.
    let db_a = dir.path().join("crash_uncommitted.sqlite");
    let status = Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("wal_and_recovery::wal_crash_recovery_uncommitted_and_uncheckpointed")
        .env(MODE_ENV, "uncommitted")
        .env(DB_ENV, &db_a)
        .status()
        .unwrap();
    assert!(!status.success(), "child must terminate via abort()");

    let (_db, conn) =
        open_rw_nofollow(&db_a, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM t").unwrap(), 1);
    assert_eq!(
        query_string(&conn, "SELECT v FROM t WHERE id = 1").unwrap(),
        "committed"
    );
    assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");

    // (b) Committed 50-row uncheckpointed WAL survives abrupt process abort().
    let db_b = dir.path().join("crash_uncheckpointed.sqlite");
    let status = Command::new(std::env::current_exe().unwrap())
        .arg("--exact")
        .arg("wal_and_recovery::wal_crash_recovery_uncommitted_and_uncheckpointed")
        .env(MODE_ENV, "uncheckpointed")
        .env(DB_ENV, &db_b)
        .status()
        .unwrap();
    assert!(!status.success(), "child must terminate via abort()");

    let wal_b = Path::new(&format!("{}-wal", db_b.display())).to_path_buf();
    let wal_len = fs::metadata(&wal_b).unwrap().len();
    assert!(
        wal_len > 0,
        "expected non-empty uncheckpointed -wal, got {wal_len}"
    );

    let (_db, conn) =
        open_rw_nofollow(&db_b, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM t").unwrap(), 50);
    assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
}

/// Matrix Row 3: Interrupted database opens (new-file init & committed uncheckpointed WAL reopen).
#[test]
fn interrupted_open_new_file_and_uncheckpointed_wal() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_ROW3_MODE";
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW3_DB";

    if let (Ok(mode), Ok(path)) = (std::env::var(MODE_ENV), std::env::var(DB_ENV)) {
        let p = Path::new(&path);
        match mode.as_str() {
            "abort_new_init" => {
                let (_db, conn) =
                    open_rw_nofollow(p, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "CREATE TABLE items (id INTEGER PRIMARY KEY)").unwrap();
                // Abort before PRAGMA user_version = 1 and COMMIT.
                std::process::abort();
            }
            "abort_wal_pread" => {
                let plan = Arc::new(FaultPlan {
                    abort_on_pread_suffix: Some(("-wal".into(), 1)),
                    ..Default::default()
                });
                let io = Arc::new(FaultIo::new(p, plan));
                let _ = open_db(
                    p,
                    OpenFlags::Create,
                    DatabaseOpts::new().with_multiprocess_wal(true),
                    io,
                );
                // If open did not read -wal immediately, trigger a query.
                std::process::abort();
            }
            "seed_uncheckpointed_50" => {
                let (_db, conn) =
                    open_rw_nofollow(p, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
                exec(&conn, "PRAGMA wal_autocheckpoint = 0").unwrap();
                exec(
                    &conn,
                    "CREATE TABLE items (id INTEGER PRIMARY KEY, body TEXT)",
                )
                .unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 1..=50 {
                    exec(
                        &conn,
                        &format!("INSERT INTO items VALUES ({i}, 'payload-{i}')"),
                    )
                    .unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                std::process::abort();
            }
            other => panic!("unknown child mode: {other}"),
        }
    }

    let dir = tempfile::tempdir().unwrap();
    let exe = std::env::current_exe().unwrap();
    let test_name = "wal_and_recovery::interrupted_open_new_file_and_uncheckpointed_wal";

    // (a) Child SIGABRT mid-new-file BEGIN IMMEDIATE init before user_version = 1 commit.
    let db_a = dir.path().join("init_abort.sqlite");
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "abort_new_init")
        .env(DB_ENV, &db_a)
        .status()
        .unwrap();
    assert!(!st.success());
    {
        let (_db, conn) = open_ro_nofollow(&db_a, OpenFlags::ReadOnly).unwrap();
        assert_eq!(query_i64(&conn, "PRAGMA user_version").unwrap(), 0);
        assert_eq!(
            query_i64(
                &conn,
                "SELECT count(*) FROM sqlite_schema WHERE type='table'"
            )
            .unwrap(),
            0
        );
    }
    {
        let (_db, conn) =
            open_rw_nofollow(&db_a, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE; CREATE TABLE items (id INTEGER PRIMARY KEY); PRAGMA user_version = 1; COMMIT;",
        )
        .unwrap();
        assert_eq!(query_i64(&conn, "PRAGMA user_version").unwrap(), 1);
        assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
    }

    // (b) Injected pwrite error on 1st write during new-file init fails cleanly; retry succeeds.
    let db_b = dir.path().join("init_pwrite_err.sqlite");
    {
        let plan = Arc::new(FaultPlan {
            fail_pwrite_suffix: Some(("init_pwrite_err.sqlite".into(), 1)),
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&db_b, plan));
        let opened = open_db(
            &db_b,
            OpenFlags::Create,
            DatabaseOpts::new().with_multiprocess_wal(true),
            io,
        );
        let init_res = opened.and_then(|db| {
            let conn = db.connect()?;
            exec_batch(
                &conn,
                "BEGIN IMMEDIATE; CREATE TABLE items (id INTEGER PRIMARY KEY); PRAGMA user_version = 1; COMMIT;",
            )
        });
        assert!(init_res.is_err(), "injected pwrite fault must fail init");
    }
    {
        let (_db, conn) =
            open_rw_nofollow(&db_b, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY); PRAGMA user_version = 1; COMMIT;",
        )
        .unwrap();
        assert_eq!(query_i64(&conn, "PRAGMA user_version").unwrap(), 1);
        assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
    }

    // (c) Injected -wal pread error AND child SIGABRT during reopen of 50-row uncheckpointed WAL.
    let db_c = dir.path().join("reopen_wal_fault.sqlite");
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "seed_uncheckpointed_50")
        .env(DB_ENV, &db_c)
        .status()
        .unwrap();
    assert!(!st.success());
    let wal_c = Path::new(&format!("{}-wal", db_c.display())).to_path_buf();
    assert!(fs::metadata(&wal_c).unwrap().len() > 0);

    // Fault 1: injected -wal pread error on reopen (read-only path scans -wal from disk).
    {
        let plan = Arc::new(FaultPlan {
            fail_pread_suffix: Some(("-wal".into(), 1)),
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new_readonly(&db_c, plan));
        let res = open_db(&db_c, OpenFlags::ReadOnly, DatabaseOpts::new(), io);
        assert!(res.is_err(), "injected -wal pread fault must fail reopen");
    }
    // Fault 2: child SIGABRT on -wal pread during reopen.
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "abort_wal_pread")
        .env(DB_ENV, &db_c)
        .status()
        .unwrap();
    assert!(!st.success());

    // Retry recovers all 50 rows and accepts a 51st write cleanly.
    let (_db, conn) =
        open_rw_nofollow(&db_c, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM items").unwrap(), 50);
    exec(&conn, "INSERT INTO items VALUES (51, 'post-recovery')").unwrap();
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM items").unwrap(), 51);
    assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
}

/// Matrix Row 4: `PRAGMA journal_mode = DELETE` stays `wal`; `wal_checkpoint(TRUNCATE)` zeroes `-wal`.
#[test]
fn journal_mode_delete_stays_wal() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row4.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();

    exec(&conn, "CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)").unwrap();
    exec(&conn, "INSERT INTO kv VALUES ('a', '1')").unwrap();
    assert_eq!(
        query_string(&conn, "PRAGMA journal_mode = DELETE").unwrap(),
        "wal"
    );

    let (busy, log, checkpointed) = checkpoint_truncate(&conn).unwrap();
    assert_eq!(busy, 0);
    assert_eq!(log, checkpointed);
    let wal_path = Path::new(&format!("{}-wal", db_path.display())).to_path_buf();
    let wal_len = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
    assert_eq!(wal_len, 0, "wal_checkpoint(TRUNCATE) must zero -wal");
}
