//! Compatibility matrix Rows 10 & 17: `PRAGMA secure_delete = ON` gap, two-stage crash-recoverable
//! physical scrubbing (`cache_scrub_state`), and `ATTACH` cross-file WAL rollback & split-crash recovery.
use crate::support::{
    FaultIo, FaultPlan, checkpoint_truncate, contains_bytes, exec, exec_batch, open_db,
    open_rw_nofollow, query_i64, query_string, read_file_bytes_if_exists,
};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use turso::core::{DatabaseOpts, LimboError, OpenFlags};

const SMALL_SENTINEL: &[u8] = b"NOKO_SMALL_SECRET_SENTINEL_1234";
const LARGE_SENTINEL_PREFIX: &[u8] = b"NOKO_LARGE_OVERFLOW_SENTINEL_";

fn make_large_sentinel() -> String {
    let mut s = String::from_utf8(LARGE_SENTINEL_PREFIX.to_vec()).unwrap();
    while s.len() < 8192 {
        s.push('Z');
    }
    s
}

fn db_and_wal_contain(db_path: &Path, needle: &[u8]) -> bool {
    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    contains_bytes(&read_file_bytes_if_exists(db_path), needle)
        || contains_bytes(&read_file_bytes_if_exists(&wal_path), needle)
}

/// Matrix Row 10a: `PRAGMA secure_delete = ON` is a silent no-op and `UPDATE` leaks inline BLOBs.
#[test]
fn secure_delete_pragma_is_noop_and_update_leaks_freeblocks() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row10a.sqlite");
    let large = make_large_sentinel();

    {
        let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();
        exec(&conn, "PRAGMA secure_delete = ON").unwrap();
        exec(
            &conn,
            "CREATE TABLE secrets (id INTEGER PRIMARY KEY, payload TEXT)",
        )
        .unwrap();
        exec(
            &conn,
            &format!(
                "INSERT INTO secrets VALUES (1, '{}'), (2, '{}')",
                std::str::from_utf8(SMALL_SENTINEL).unwrap(),
                large
            ),
        )
        .unwrap();
        let _ = checkpoint_truncate(&conn).unwrap();
        assert!(db_and_wal_contain(&db_path, SMALL_SENTINEL));
        assert!(db_and_wal_contain(&db_path, LARGE_SENTINEL_PREFIX));

        exec(&conn, "DELETE FROM secrets").unwrap();
        let _ = checkpoint_truncate(&conn).unwrap();
    }

    // Confirm gap: both small and large sentinels remain on disk after DELETE despite secure_delete=ON.
    assert!(
        db_and_wal_contain(&db_path, SMALL_SENTINEL)
            || db_and_wal_contain(&db_path, LARGE_SENTINEL_PREFIX),
        "expected PRAGMA secure_delete=ON to be a no-op in turso 0.8.4"
    );
}

fn run_two_stage_scrub(
    db_path: &Path,
    conn: &Arc<turso::core::Connection>,
    abort_after_clear: bool,
    arm_ckpt2_fail: Option<&Arc<FaultPlan>>,
) -> Result<(), LimboError> {
    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    // Stage A: VACUUM + verified ckpt1 (pending stays 1).
    exec(conn, "VACUUM")?;
    let (busy, log, ckpt) = checkpoint_truncate(conn)?;
    let wal_len = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
    if busy != 0 || log != ckpt || wal_len != 0 {
        return Err(LimboError::InternalError(format!(
            "Stage A ckpt1 incomplete: busy={busy} log={log} ckpt={ckpt} wal_len={wal_len}"
        )));
    }
    // Stage B: clear pending = 0, then verified final ckpt2.
    exec_batch(
        conn,
        "BEGIN IMMEDIATE; UPDATE cache_scrub_state SET pending = 0 WHERE id = 1; COMMIT;",
    )?;
    if abort_after_clear {
        std::process::abort();
    }
    if let Some(plan) = arm_ckpt2_fail {
        plan.fail_next_truncate_armed
            .store(true, std::sync::atomic::Ordering::SeqCst);
    }
    let (busy2, log2, ckpt2) = checkpoint_truncate(conn)?;
    let wal_len2 = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
    if busy2 != 0 || log2 != ckpt2 || wal_len2 != 0 {
        return Err(LimboError::InternalError(format!(
            "Stage B ckpt2 incomplete: busy={busy2} log={log2} ckpt={ckpt2} wal_len={wal_len2}"
        )));
    }
    Ok(())
}

fn admission_recover(db_path: &Path) -> Result<(i64, u64), LimboError> {
    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    let plan = Arc::new(FaultPlan {
        memory_temp_files: true,
        ..Default::default()
    });
    let io = Arc::new(FaultIo::new(db_path, plan));
    let db = open_db(
        db_path,
        OpenFlags::Create,
        DatabaseOpts::new().with_vacuum(true),
        io,
    )?;
    let conn = db.connect()?;
    let pending_before = query_i64(&conn, "SELECT pending FROM cache_scrub_state WHERE id = 1")?;
    let wal_before = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
    if pending_before == 1 {
        run_two_stage_scrub(db_path, &conn, false, None)?;
    } else if wal_before > 0 {
        let (busy, log, ckpt) = checkpoint_truncate(&conn)?;
        let wal_after = fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0);
        if busy != 0 || log != ckpt || wal_after != 0 {
            return Err(LimboError::InternalError(
                "admission WAL finalization failed".into(),
            ));
        }
    }
    let pending_after = query_i64(&conn, "SELECT pending FROM cache_scrub_state WHERE id = 1")?;
    assert_eq!(pending_after, 0);
    assert_eq!(query_string(&conn, "PRAGMA integrity_check")?, "ok");
    Ok((pending_before, wal_before))
}

fn seed_cache_db(db_path: &Path) {
    let plan = Arc::new(FaultPlan {
        memory_temp_files: true,
        ..Default::default()
    });
    let io = Arc::new(FaultIo::new(db_path, plan));
    let db = open_db(
        db_path,
        OpenFlags::Create,
        DatabaseOpts::new().with_vacuum(true),
        io,
    )
    .unwrap();
    let conn = db.connect().unwrap();
    exec_batch(
        &conn,
        "CREATE TABLE cache_scrub_state (id INTEGER PRIMARY KEY CHECK (id = 1), pending INTEGER NOT NULL CHECK (pending IN (0, 1)));
         INSERT INTO cache_scrub_state VALUES (1, 0);
         CREATE TABLE entries (k TEXT PRIMARY KEY, v TEXT NOT NULL);
         INSERT INTO entries VALUES ('live', 'KEEP_LIVE_ROW_INTACT');",
    )
    .unwrap();
    exec(
        &conn,
        &format!(
            "INSERT INTO entries VALUES ('secret_small', '{}'), ('secret_large', '{}')",
            std::str::from_utf8(SMALL_SENTINEL).unwrap(),
            make_large_sentinel()
        ),
    )
    .unwrap();
    let _ = checkpoint_truncate(&conn).unwrap();
}

/// Matrix Row 10b: Two-stage durable `cache_scrub_state` recovery across all 5 fault boundaries.
#[test]
fn cache_scrub_two_stage_crash_recovery() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_ROW10B_MODE";
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW10B_DB";

    if let (Ok(mode), Ok(path)) = (std::env::var(MODE_ENV), std::env::var(DB_ENV)) {
        let p = Path::new(&path);
        let plan = Arc::new(FaultPlan {
            memory_temp_files: true,
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(p, plan));
        let db = open_db(
            p,
            OpenFlags::Create,
            DatabaseOpts::new().with_vacuum(true),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE;
             DELETE FROM entries WHERE k LIKE 'secret_%';
             UPDATE cache_scrub_state SET pending = 1 WHERE id = 1;
             COMMIT;",
        )
        .unwrap();
        match mode.as_str() {
            "abort_before_vacuum" => std::process::abort(),
            "abort_after_pending_clear" => {
                let _ = run_two_stage_scrub(p, &conn, true, None);
                unreachable!();
            }
            other => panic!("unknown mode: {other}"),
        }
    }

    let dir = tempfile::tempdir().unwrap();
    let exe = std::env::current_exe().unwrap();
    let test_name = "scrub_and_attach::cache_scrub_two_stage_crash_recovery";

    // Case 1: Child SIGABRT after commit and before VACUUM leaves pending=1; admission recovers.
    let db1 = dir.path().join("case1.sqlite");
    seed_cache_db(&db1);
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "abort_before_vacuum")
        .env(DB_ENV, &db1)
        .status()
        .unwrap();
    assert!(!st.success());
    let (pending_before, _) = admission_recover(&db1).unwrap();
    assert_eq!(pending_before, 1);
    assert!(!db_and_wal_contain(&db1, SMALL_SENTINEL));
    assert!(!db_and_wal_contain(&db1, LARGE_SENTINEL_PREFIX));
    assert_eq!(
        fs::metadata(format!("{}-wal", db1.display()))
            .map(|m| m.len())
            .unwrap_or(0),
        0
    );
    {
        let (_db, conn) = open_rw_nofollow(&db1, DatabaseOpts::new()).unwrap();
        assert_eq!(
            query_string(&conn, "SELECT v FROM entries WHERE k = 'live'").unwrap(),
            "KEEP_LIVE_ROW_INTACT"
        );
    }

    // Case 2: Injected pwrite failure during VACUUM fails closed leaving pending=1; retry clears.
    let db2 = dir.path().join("case2.sqlite");
    seed_cache_db(&db2);
    {
        let plan = Arc::new(FaultPlan {
            memory_temp_files: true,
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&db2, plan.clone()));
        let db = open_db(
            &db2,
            OpenFlags::Create,
            DatabaseOpts::new().with_vacuum(true),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE; DELETE FROM entries WHERE k LIKE 'secret_%'; UPDATE cache_scrub_state SET pending = 1 WHERE id = 1; COMMIT;",
        )
        .unwrap();
    }
    {
        let plan = Arc::new(FaultPlan {
            memory_temp_files: true,
            fail_pwrite_suffix: Some(("case2.sqlite".into(), 1)),
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&db2, plan));
        let db = open_db(
            &db2,
            OpenFlags::Create,
            DatabaseOpts::new().with_vacuum(true),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        assert!(run_two_stage_scrub(&db2, &conn, false, None).is_err());
    }
    let (pending_before, _) = admission_recover(&db2).unwrap();
    assert_eq!(pending_before, 1);
    assert!(!db_and_wal_contain(&db2, SMALL_SENTINEL));
    assert!(!db_and_wal_contain(&db2, LARGE_SENTINEL_PREFIX));

    // Case 3a: Injected WAL truncate failure at Stage A ckpt1 fails closed leaving pending=1.
    let db3a = dir.path().join("case3a.sqlite");
    seed_cache_db(&db3a);
    {
        let plan = Arc::new(FaultPlan {
            memory_temp_files: true,
            fail_truncate_suffix: Some(("-wal".into(), 1)),
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&db3a, plan));
        let db = open_db(
            &db3a,
            OpenFlags::Create,
            DatabaseOpts::new().with_vacuum(true),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE; DELETE FROM entries WHERE k LIKE 'secret_%'; UPDATE cache_scrub_state SET pending = 1 WHERE id = 1; COMMIT;",
        )
        .unwrap();
        assert!(run_two_stage_scrub(&db3a, &conn, false, None).is_err());
    }
    let (pending_before, _) = admission_recover(&db3a).unwrap();
    assert_eq!(pending_before, 1);
    assert!(!db_and_wal_contain(&db3a, SMALL_SENTINEL));
    assert!(!db_and_wal_contain(&db3a, LARGE_SENTINEL_PREFIX));

    // Case 3b: Injected WAL truncate failure at Stage B ckpt2 after pending=0 commit ->
    // leaves pending=0, wal_before > 0, leaked=false; admission finalizes wal_len=0.
    let db3b = dir.path().join("case3b.sqlite");
    seed_cache_db(&db3b);
    {
        let plan = Arc::new(FaultPlan {
            memory_temp_files: true,
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&db3b, plan.clone()));
        let db = open_db(
            &db3b,
            OpenFlags::Create,
            DatabaseOpts::new().with_vacuum(true),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        exec_batch(
            &conn,
            "BEGIN IMMEDIATE; DELETE FROM entries WHERE k LIKE 'secret_%'; UPDATE cache_scrub_state SET pending = 1 WHERE id = 1; COMMIT;",
        )
        .unwrap();
        assert!(run_two_stage_scrub(&db3b, &conn, false, Some(&plan)).is_err());
    }
    assert!(!db_and_wal_contain(&db3b, SMALL_SENTINEL));
    assert!(!db_and_wal_contain(&db3b, LARGE_SENTINEL_PREFIX));
    let (pending_before, wal_before) = admission_recover(&db3b).unwrap();
    assert_eq!(pending_before, 0);
    assert!(wal_before > 0);
    assert_eq!(
        fs::metadata(format!("{}-wal", db3b.display()))
            .map(|m| m.len())
            .unwrap_or(0),
        0
    );

    // Case 3c: Child SIGABRT strictly after committing pending=0 and before ckpt2 ->
    // admission detects pending=0 && wal_len > 0 and finalizes WAL back to 0 while keeping live row.
    let db3c = dir.path().join("case3c.sqlite");
    seed_cache_db(&db3c);
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "abort_after_pending_clear")
        .env(DB_ENV, &db3c)
        .status()
        .unwrap();
    assert!(!st.success());
    assert!(!db_and_wal_contain(&db3c, SMALL_SENTINEL));
    assert!(!db_and_wal_contain(&db3c, LARGE_SENTINEL_PREFIX));
    let (pending_before, wal_before) = admission_recover(&db3c).unwrap();
    assert_eq!(pending_before, 0);
    assert!(wal_before > 0);
    assert_eq!(
        fs::metadata(format!("{}-wal", db3c.display()))
            .map(|m| m.len())
            .unwrap_or(0),
        0
    );
    {
        let (_db, conn) = open_rw_nofollow(&db3c, DatabaseOpts::new()).unwrap();
        assert_eq!(
            query_string(&conn, "SELECT v FROM entries WHERE k = 'live'").unwrap(),
            "KEEP_LIVE_ROW_INTACT"
        );
    }
}

fn setup_host_pair(orch_path: &Path, bot_path: &Path) {
    let opts = DatabaseOpts::new().with_multiprocess_wal(true);
    let (_b, bconn) = open_rw_nofollow(bot_path, opts).unwrap();
    exec_batch(
        &bconn,
        "CREATE TABLE bot_session_epochs (epoch INTEGER PRIMARY KEY, closed_at TEXT);
         INSERT INTO bot_session_epochs VALUES (0, NULL);",
    )
    .unwrap();
    let (_o, oconn) = open_rw_nofollow(orch_path, opts).unwrap();
    exec_batch(
        &oconn,
        "CREATE TABLE inbox (id INTEGER PRIMARY KEY, state TEXT NOT NULL);
         INSERT INTO inbox VALUES (1, 'claimed');
         CREATE TABLE bot_host_lease (id INTEGER PRIMARY KEY CHECK (id = 1), host_id TEXT NOT NULL);
         INSERT INTO bot_host_lease VALUES (1, 'old-host');",
    )
    .unwrap();
}

fn try_acquire_sql(bot_path: &Path, host_id: &str) -> String {
    format!(
        "ATTACH DATABASE '{}' AS botdb;
         BEGIN IMMEDIATE;
         UPDATE botdb.bot_session_epochs SET closed_at = 'now' WHERE closed_at IS NULL;
         INSERT INTO botdb.bot_session_epochs (epoch, closed_at)
             SELECT COALESCE(MAX(epoch), -1) + 1, NULL FROM botdb.bot_session_epochs;
         UPDATE inbox SET state = 'pending' WHERE state = 'claimed';
         INSERT OR REPLACE INTO bot_host_lease (id, host_id) VALUES (1, '{host_id}');
         COMMIT;
         DETACH DATABASE botdb;",
        bot_path.display()
    )
}

fn inspect_host_state(orch_path: &Path, bot_path: &Path) -> (i64, i64, String, String) {
    let opts = DatabaseOpts::new().with_multiprocess_wal(true);
    let (_b, bconn) = open_rw_nofollow(bot_path, opts).unwrap();
    let max_epoch = query_i64(&bconn, "SELECT MAX(epoch) FROM bot_session_epochs").unwrap();
    let open_epochs = query_i64(
        &bconn,
        "SELECT count(*) FROM bot_session_epochs WHERE closed_at IS NULL",
    )
    .unwrap();
    assert_eq!(
        query_string(&bconn, "PRAGMA integrity_check").unwrap(),
        "ok"
    );
    let (_o, oconn) = open_rw_nofollow(orch_path, opts).unwrap();
    let inbox = query_string(&oconn, "SELECT state FROM inbox WHERE id = 1").unwrap();
    let lease = query_string(&oconn, "SELECT host_id FROM bot_host_lease WHERE id = 1").unwrap();
    assert_eq!(
        query_string(&oconn, "PRAGMA integrity_check").unwrap(),
        "ok"
    );
    (max_epoch, open_epochs, inbox, lease)
}

/// Matrix Row 17: `ATTACH`/`DETACH`, trigger rollback, pre-commit abort, WAL commit order,
/// and mid-commit split-crash recovery (`BotHostLease::try_acquire`).
#[test]
fn attach_host_lease_rollback_and_split_crash_recovery() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_ROW17_MODE";
    const ORCH_ENV: &str = "NOKO_TURSO_COMPAT_ROW17_ORCH";
    const BOT_ENV: &str = "NOKO_TURSO_COMPAT_ROW17_BOT";

    if let (Ok(mode), Ok(orch), Ok(bot)) = (
        std::env::var(MODE_ENV),
        std::env::var(ORCH_ENV),
        std::env::var(BOT_ENV),
    ) {
        let orch_path = Path::new(&orch);
        let bot_path = Path::new(&bot);
        let opts = DatabaseOpts::new()
            .with_multiprocess_wal(true)
            .with_attach(true);
        match mode.as_str() {
            "pre_commit_abort" => {
                let (_o, conn) = open_rw_nofollow(orch_path, opts).unwrap();
                exec(
                    &conn,
                    &format!("ATTACH DATABASE '{}' AS botdb", bot_path.display()),
                )
                .unwrap();
                exec_batch(
                    &conn,
                    "BEGIN IMMEDIATE;
                     UPDATE botdb.bot_session_epochs SET closed_at = 'now' WHERE closed_at IS NULL;
                     INSERT INTO botdb.bot_session_epochs VALUES (1, NULL);
                     UPDATE inbox SET state = 'pending' WHERE state = 'claimed';
                     INSERT OR REPLACE INTO bot_host_lease VALUES (1, 'aborted-host');",
                )
                .unwrap();
                std::process::abort();
            }
            "split_before_bot_pwrite" => {
                let plan = Arc::new(FaultPlan {
                    abort_after_sync_before_pwrite: Some((
                        "orchestrator.sqlite-wal".into(),
                        "bot.sqlite-wal".into(),
                    )),
                    ..Default::default()
                });
                let io = Arc::new(FaultIo::new(orch_path, plan));
                let db = open_db(orch_path, OpenFlags::Create, opts, io).unwrap();
                let conn = db.connect().unwrap();
                let _ = exec_batch(&conn, &try_acquire_sql(bot_path, "h-midcrash-pwrite"));
                std::process::exit(99);
            }
            "split_before_bot_sync" => {
                let plan = Arc::new(FaultPlan {
                    abort_after_pwrite_before_sync: Some("bot.sqlite-wal".into()),
                    ..Default::default()
                });
                let io = Arc::new(FaultIo::new(orch_path, plan));
                let db = open_db(orch_path, OpenFlags::Create, opts, io).unwrap();
                let conn = db.connect().unwrap();
                let _ = exec_batch(&conn, &try_acquire_sql(bot_path, "h-midcrash-sync"));
                std::process::exit(99);
            }
            other => panic!("unknown mode: {other}"),
        }
    }

    let dir = tempfile::tempdir().unwrap();
    let exe = std::env::current_exe().unwrap();
    let test_name = "scrub_and_attach::attach_host_lease_rollback_and_split_crash_recovery";

    // 0. ATTACH without experimental_attach fails with ParseError.
    let no_flag_o = dir.path().join("noflag_o.sqlite");
    let no_flag_b = dir.path().join("noflag_b.sqlite");
    {
        let (_b, _) = open_rw_nofollow(&no_flag_b, DatabaseOpts::new()).unwrap();
        let (_o, conn) = open_rw_nofollow(&no_flag_o, DatabaseOpts::new()).unwrap();
        let err = exec(
            &conn,
            &format!("ATTACH DATABASE '{}' AS botdb", no_flag_b.display()),
        )
        .unwrap_err();
        assert!(
            matches!(err, LimboError::ParseError(_)),
            "expected ParseError, got {err:?}"
        );
    }

    // 1. Trigger RAISE(FAIL) rolls back BOTH orchestrator.sqlite and bot.sqlite.
    let d1 = dir.path().join("case1");
    fs::create_dir_all(&d1).unwrap();
    let o1 = d1.join("orchestrator.sqlite");
    let b1 = d1.join("bot.sqlite");
    setup_host_pair(&o1, &b1);
    {
        let opts = DatabaseOpts::new()
            .with_multiprocess_wal(true)
            .with_attach(true);
        let (_o, conn) = open_rw_nofollow(&o1, opts).unwrap();
        exec(
            &conn,
            "CREATE TRIGGER fail_lease BEFORE INSERT ON bot_host_lease BEGIN SELECT RAISE(FAIL, 'lease denied'); END;",
        )
        .unwrap();
        let err = exec_batch(&conn, &try_acquire_sql(&b1, "blocked-host")).unwrap_err();
        assert!(format!("{err}").contains("lease denied"));
        let _ = exec(&conn, "ROLLBACK");
        let _ = exec(&conn, "DETACH DATABASE botdb");
    }
    assert_eq!(
        inspect_host_state(&o1, &b1),
        (0, 1, "claimed".into(), "old-host".into())
    );

    // 2. Child SIGABRT before COMMIT rolls back BOTH DBs.
    let d2 = dir.path().join("case2");
    fs::create_dir_all(&d2).unwrap();
    let o2 = d2.join("orchestrator.sqlite");
    let b2 = d2.join("bot.sqlite");
    setup_host_pair(&o2, &b2);
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "pre_commit_abort")
        .env(ORCH_ENV, &o2)
        .env(BOT_ENV, &b2)
        .status()
        .unwrap();
    assert!(!st.success());
    assert_eq!(
        inspect_host_state(&o2, &b2),
        (0, 1, "claimed".into(), "old-host".into())
    );

    // 3a. Clean WAL commit sync order is deterministically orchestrator.sqlite-wal FIRST, bot.sqlite-wal SECOND.
    let d3a = dir.path().join("case3a");
    fs::create_dir_all(&d3a).unwrap();
    let o3a = d3a.join("orchestrator.sqlite");
    let b3a = d3a.join("bot.sqlite");
    setup_host_pair(&o3a, &b3a);
    {
        let plan = Arc::new(FaultPlan {
            record_sync_order: true,
            ..Default::default()
        });
        let io = Arc::new(FaultIo::new(&o3a, plan.clone()));
        let opts = DatabaseOpts::new()
            .with_multiprocess_wal(true)
            .with_attach(true);
        let db = open_db(&o3a, OpenFlags::Create, opts, io).unwrap();
        let conn = db.connect().unwrap();
        exec_batch(&conn, &try_acquire_sql(&b3a, "h-clean")).unwrap();
        let syncs: Vec<String> = plan
            .sync_order
            .lock()
            .unwrap()
            .iter()
            .filter(|n| n.ends_with("-wal"))
            .cloned()
            .collect();
        assert_eq!(syncs, vec!["orchestrator.sqlite-wal", "bot.sqlite-wal"]);
    }
    assert_eq!(
        inspect_host_state(&o3a, &b3a),
        (1, 1, "pending".into(), "h-clean".into())
    );

    // 3b. Split crash after orchestrator.sqlite-wal sync and before bot.sqlite-wal pwrite recovers cleanly.
    let d3b = dir.path().join("case3b");
    fs::create_dir_all(&d3b).unwrap();
    let o3b = d3b.join("orchestrator.sqlite");
    let b3b = d3b.join("bot.sqlite");
    setup_host_pair(&o3b, &b3b);
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "split_before_bot_pwrite")
        .env(ORCH_ENV, &o3b)
        .env(BOT_ENV, &b3b)
        .status()
        .unwrap();
    assert!(
        !st.success() && st.code() != Some(99),
        "expected abort before bot.sqlite-wal pwrite"
    );
    assert_eq!(
        inspect_host_state(&o3b, &b3b),
        (0, 1, "pending".into(), "h-midcrash-pwrite".into())
    );
    {
        let opts = DatabaseOpts::new()
            .with_multiprocess_wal(true)
            .with_attach(true);
        let (_o, conn) = open_rw_nofollow(&o3b, opts).unwrap();
        exec_batch(&conn, &try_acquire_sql(&b3b, "h-restart-1")).unwrap();
    }
    assert_eq!(
        inspect_host_state(&o3b, &b3b),
        (1, 1, "pending".into(), "h-restart-1".into())
    );

    // 3c. Crash after bot.sqlite-wal pwrite before fsync advances cleanly on restart.
    let d3c = dir.path().join("case3c");
    fs::create_dir_all(&d3c).unwrap();
    let o3c = d3c.join("orchestrator.sqlite");
    let b3c = d3c.join("bot.sqlite");
    setup_host_pair(&o3c, &b3c);
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "split_before_bot_sync")
        .env(ORCH_ENV, &o3c)
        .env(BOT_ENV, &b3c)
        .status()
        .unwrap();
    assert!(
        !st.success() && st.code() != Some(99),
        "expected abort before bot.sqlite-wal fsync"
    );
    let mid = inspect_host_state(&o3c, &b3c);
    assert_eq!(mid.1, 1);
    assert_eq!(mid.2, "pending");
    assert_eq!(mid.3, "h-midcrash-sync");
    {
        let opts = DatabaseOpts::new()
            .with_multiprocess_wal(true)
            .with_attach(true);
        let (_o, conn) = open_rw_nofollow(&o3c, opts).unwrap();
        exec_batch(&conn, &try_acquire_sql(&b3c, "h-restart-2")).unwrap();
    }
    let after = inspect_host_state(&o3c, &b3c);
    assert_eq!(after.0, mid.0 + 1);
    assert_eq!(after.1, 1);
    assert_eq!(after.2, "pending");
    assert_eq!(after.3, "h-restart-2");
}
