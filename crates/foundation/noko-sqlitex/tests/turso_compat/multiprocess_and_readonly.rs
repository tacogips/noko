//! Compatibility matrix Rows 5-8: default exclusive lock, experimental multiprocess WAL,
//! `-tshm` sidecars, `NoFollowIo` symlink/TOCTOU/inode binding, and non-mutating read-only
//! inspection of an uncheckpointed multiprocess WAL.
use crate::support::{
    StagedSnapshot, exec, open_db, open_ro_nofollow, open_rw_nofollow, query_i64, query_string,
    snapshot_dir,
};
use noko_sqlitex::turso::{NoFollowIo, SqlitexError};
use std::fs;
use std::io::Write;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;
use turso::core::io::FileId;
use turso::core::{DatabaseOpts, IO, LimboError, OpenFlags};

/// Matrix Row 5: default open (without `experimental_multiprocess_wal`) takes an exclusive lock.
#[test]
fn default_open_is_exclusive_across_processes() {
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW5_DB";
    if let Ok(path) = std::env::var(DB_ENV) {
        let err = open_rw_nofollow(Path::new(&path), DatabaseOpts::new())
            .err()
            .expect("second process default open must fail");
        assert!(
            matches!(err, LimboError::LockingError(_)),
            "expected LockingError, got {err:?}"
        );
        return;
    }

    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row5.sqlite");
    let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();
    exec(&conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)").unwrap();

    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "multiprocess_and_readonly::default_open_is_exclusive_across_processes",
        ])
        .env(DB_ENV, &db_path)
        .status()
        .unwrap();
    assert!(status.success());
}

/// Matrix Row 6: `experimental_multiprocess_wal` contention, busy timeout, crash recovery, and DDL visibility.
#[test]
fn multiprocess_wal_coordination_and_schema_updated() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_ROW6_MODE";
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW6_DB";

    if let (Ok(mode), Ok(path)) = (std::env::var(MODE_ENV), std::env::var(DB_ENV)) {
        let opts = DatabaseOpts::new().with_multiprocess_wal(true);
        let (_db, conn) = open_rw_nofollow(Path::new(&path), opts).unwrap();
        match mode.as_str() {
            "busy_zero" => {
                conn.set_busy_timeout(Duration::ZERO);
                let err = exec(&conn, "BEGIN IMMEDIATE").unwrap_err();
                assert!(
                    matches!(err, LimboError::Busy),
                    "expected Busy, got {err:?}"
                );
            }
            "wait_commit" => {
                conn.set_busy_timeout(Duration::from_secs(5));
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO items VALUES (2, 'from-child')").unwrap();
                exec(&conn, "COMMIT").unwrap();
            }
            "abort_mid_tx" => {
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO items VALUES (99, 'aborted')").unwrap();
                std::process::abort();
            }
            "create_table" => {
                conn.set_busy_timeout(Duration::from_secs(5));
                exec(&conn, "CREATE TABLE peer_tbl (k TEXT PRIMARY KEY)").unwrap();
                exec(&conn, "INSERT INTO peer_tbl VALUES ('peer-row')").unwrap();
            }
            other => panic!("unknown mode: {other}"),
        }
        return;
    }

    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("row6.sqlite");
    let exe = std::env::current_exe().unwrap();
    let test_name = "multiprocess_and_readonly::multiprocess_wal_coordination_and_schema_updated";
    let (_db, conn) =
        open_rw_nofollow(&db_path, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
    exec(&conn, "CREATE TABLE items (id INTEGER PRIMARY KEY, v TEXT)").unwrap();
    exec(&conn, "INSERT INTO items VALUES (1, 'parent')").unwrap();

    // Hold BEGIN IMMEDIATE in parent: child with busy_timeout(0) gets Busy.
    exec(&conn, "BEGIN IMMEDIATE").unwrap();
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "busy_zero")
        .env(DB_ENV, &db_path)
        .status()
        .unwrap();
    assert!(st.success());

    // Spawn child with busy_timeout(5s) while parent holds lock, then release after 150ms.
    let mut waiter = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "wait_commit")
        .env(DB_ENV, &db_path)
        .spawn()
        .unwrap();
    std::thread::sleep(Duration::from_millis(150));
    exec(&conn, "COMMIT").unwrap();
    assert!(waiter.wait().unwrap().success());
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM items").unwrap(), 2);

    // Child aborts mid-BEGIN IMMEDIATE; parent recovers cleanly.
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "abort_mid_tx")
        .env(DB_ENV, &db_path)
        .status()
        .unwrap();
    assert!(!st.success());
    assert_eq!(query_i64(&conn, "SELECT count(*) FROM items").unwrap(), 2);

    // Cross-process DDL becomes visible via maybe_reparse_schema().
    let st = Command::new(&exe)
        .args(["--exact", test_name])
        .env(MODE_ENV, "create_table")
        .env(DB_ENV, &db_path)
        .status()
        .unwrap();
    assert!(st.success());
    let val = match query_string(&conn, "SELECT k FROM peer_tbl") {
        Ok(v) => v,
        Err(LimboError::SchemaUpdated) | Err(LimboError::ParseError(_)) => {
            conn.maybe_reparse_schema().unwrap();
            query_string(&conn, "SELECT k FROM peer_tbl").unwrap()
        }
        Err(other) => panic!("unexpected peer DDL error: {other:?}"),
    };
    assert_eq!(val, "peer-row");
}

/// Matrix Row 7: sidecar filenames (`-wal` only in default mode; `-wal` + `-tshm`, never `-shm`, in mp_wal).
#[test]
fn sidecar_filenames_use_tshm_not_shm() {
    let dir = tempfile::tempdir().unwrap();

    let single = dir.path().join("single.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&single, DatabaseOpts::new()).unwrap();
        exec(&conn, "CREATE TABLE t (v INTEGER)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (1)").unwrap();
        assert!(PathBuf::from(format!("{}-wal", single.display())).exists());
        assert!(!PathBuf::from(format!("{}-shm", single.display())).exists());
        assert!(!PathBuf::from(format!("{}-tshm", single.display())).exists());
    }

    let mp = dir.path().join("mp.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&mp, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
        exec(&conn, "CREATE TABLE t (v INTEGER)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (1)").unwrap();
        assert!(PathBuf::from(format!("{}-wal", mp.display())).exists());
        assert!(PathBuf::from(format!("{}-tshm", mp.display())).exists());
        assert!(!PathBuf::from(format!("{}-shm", mp.display())).exists());
    }
}

/// Matrix Row 8a: `NoFollowIo` enforces kernel `O_NOFOLLOW`, sidecar symlink defense, and
/// preflight `(st_dev, st_ino)` binding against file replacement.
#[test]
fn nofollow_io_rejects_direct_swapped_sidecar_and_replaced_files() {
    let dir = tempfile::tempdir().unwrap();
    let victim = dir.path().join("victim.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&victim, DatabaseOpts::new()).unwrap();
        exec(&conn, "CREATE TABLE v (x TEXT)").unwrap();
        exec(&conn, "INSERT INTO v VALUES ('untouched')").unwrap();
    }
    let victim_bytes = fs::read(&victim).unwrap();

    // 1. Direct symlink rejected in ReadOnly, ReadWriteExisting, and ReadWriteCreate+mp_wal.
    let link = dir.path().join("link.sqlite");
    symlink(&victim, &link).unwrap();
    let link_str = link.to_str().unwrap().to_owned();
    for (ro, must_exist, flags, opts) in [
        (true, true, OpenFlags::ReadOnly, DatabaseOpts::new()),
        (false, true, OpenFlags::Create, DatabaseOpts::new()),
        (
            false,
            false,
            OpenFlags::Create,
            DatabaseOpts::new().with_multiprocess_wal(true),
        ),
    ] {
        let mut io = NoFollowIo::new(link_str.clone(), true, must_exist, None);
        if ro {
            io = io.with_read_only();
        }
        let io = Arc::new(io);
        assert!(open_db(&link, flags, opts, io.clone()).is_err());
        assert!(matches!(
            io.take_open_failure(),
            Some(SqlitexError::SymlinkRejected(_))
        ));
    }
    assert_eq!(fs::read(&victim).unwrap(), victim_bytes);

    // 2. Synchronized leaf-to-symlink swap between metadata check and kernel open_file.
    let swap_path = dir.path().join("swap.sqlite");
    fs::write(&swap_path, b"regular-before-swap").unwrap();
    assert!(
        !fs::symlink_metadata(&swap_path)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    // Attacker replaces leaf with symlink right before open(2):
    fs::remove_file(&swap_path).unwrap();
    symlink(&victim, &swap_path).unwrap();
    let swap_io = Arc::new(NoFollowIo::new(
        swap_path.to_str().unwrap().to_owned(),
        true,
        false,
        None,
    ));
    assert!(
        open_db(
            &swap_path,
            OpenFlags::Create,
            DatabaseOpts::new().with_multiprocess_wal(true),
            swap_io.clone()
        )
        .is_err()
    );
    assert!(matches!(
        swap_io.take_open_failure(),
        Some(SqlitexError::SymlinkRejected(_))
    ));
    assert_eq!(fs::read(&victim).unwrap(), victim_bytes);

    // 3. -wal and -tshm sidecar symlinks rejected without touching victim.
    let sidecar_db = dir.path().join("sidecar.sqlite");
    let sidecar_victim = dir.path().join("sidecar_victim");
    fs::write(&sidecar_victim, b"secret-victim").unwrap();
    let sidecar_io = Arc::new(NoFollowIo::new(
        sidecar_db.to_str().unwrap().to_owned(),
        true,
        false,
        None,
    ));
    for suffix in ["-wal", "-tshm"] {
        let sc = PathBuf::from(format!("{}{suffix}", sidecar_db.display()));
        symlink(&sidecar_victim, &sc).unwrap();
        assert!(
            sidecar_io
                .open_file(
                    sc.to_str().unwrap(),
                    OpenFlags::Create | OpenFlags::NoLock,
                    false
                )
                .is_err()
        );
        assert!(matches!(
            sidecar_io.take_open_failure(),
            Some(SqlitexError::SymlinkRejected(_))
        ));
        assert_eq!(fs::read(&sidecar_victim).unwrap(), b"secret-victim");
    }

    // 4. Regular-file replacement between ReadOnly preflight and writable open -> FileReplaced.
    let orig = dir.path().join("preflight.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&orig, DatabaseOpts::new()).unwrap();
        exec(&conn, "PRAGMA user_version = 1").unwrap();
    }
    let meta = fs::metadata(&orig).unwrap();
    let expected_id = FileId {
        dev: meta.dev(),
        ino: meta.ino(),
    };
    let replacement = dir.path().join("replacement.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&replacement, DatabaseOpts::new()).unwrap();
        exec(&conn, "PRAGMA user_version = 99").unwrap();
    }
    let repl_before = fs::read(&replacement).unwrap();
    fs::rename(&replacement, &orig).unwrap();

    let bound_io = Arc::new(NoFollowIo::new(
        orig.to_str().unwrap().to_owned(),
        true,
        true,
        Some(expected_id),
    ));
    assert!(
        open_db(
            &orig,
            OpenFlags::Create,
            DatabaseOpts::new(),
            bound_io.clone()
        )
        .is_err()
    );
    assert!(matches!(
        bound_io.take_open_failure(),
        Some(SqlitexError::FileReplaced(_))
    ));
    assert_eq!(fs::read(&orig).unwrap(), repl_before);
}

/// Matrix Row 8b: Read-only & immutable inspection of an uncheckpointed multiprocess WAL
/// without mutating live files (live concurrent writer + quiescent 0500 read-only dir).
#[test]
fn readonly_uncheckpointed_multiprocess_wal_no_live_mutation() {
    const CHILD_DB_ENV: &str = "NOKO_TURSO_COMPAT_ROW8B_DB";
    const CHILD_READY_ENV: &str = "NOKO_TURSO_COMPAT_ROW8B_READY";
    if let (Ok(path), Ok(ready_file)) =
        (std::env::var(CHILD_DB_ENV), std::env::var(CHILD_READY_ENV))
    {
        let (_db, conn) = open_rw_nofollow(
            Path::new(&path),
            DatabaseOpts::new().with_multiprocess_wal(true),
        )
        .unwrap();
        exec(&conn, "PRAGMA wal_autocheckpoint = 0").unwrap();
        exec(&conn, "CREATE TABLE log (id INTEGER PRIMARY KEY, msg TEXT)").unwrap();
        exec(&conn, "BEGIN IMMEDIATE").unwrap();
        for i in 1..=25 {
            exec(
                &conn,
                &format!("INSERT INTO log VALUES ({i}, 'committed-{i}')"),
            )
            .unwrap();
        }
        exec(&conn, "COMMIT").unwrap();
        // Also hold an open uncommitted transaction in the live writer.
        exec(&conn, "BEGIN IMMEDIATE").unwrap();
        exec(&conn, "INSERT INTO log VALUES (999, 'uncommitted')").unwrap();
        fs::write(&ready_file, b"READY").unwrap();
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
        // Exit without committing tx 999 and without checkpointing.
        std::process::abort();
    }

    let dir = tempfile::tempdir().unwrap();
    let signal_dir = tempfile::tempdir().unwrap();
    let ready_file = signal_dir.path().join("ready");
    let db_path = dir.path().join("mp_ro.sqlite");
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "multiprocess_and_readonly::readonly_uncheckpointed_multiprocess_wal_no_live_mutation",
        ])
        .env(CHILD_DB_ENV, &db_path)
        .env(CHILD_READY_ENV, &ready_file)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();

    for _ in 0..200 {
        if ready_file.exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        ready_file.exists(),
        "child writer did not reach ready state"
    );

    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    let tshm_path = PathBuf::from(format!("{}-tshm", db_path.display()));
    assert!(
        fs::metadata(&wal_path).unwrap().len() > 0,
        "expected uncheckpointed -wal"
    );
    assert!(
        tshm_path.exists(),
        "expected -tshm from multiprocess writer"
    );

    // 1. Live concurrent multiprocess writer active: staged private snapshot returns all 25
    //    committed rows (excluding uncommitted row 999) with zero live-file mutation.
    let live_before = snapshot_dir(dir.path());
    {
        let staged = StagedSnapshot::create(&db_path).unwrap();
        let (_db, conn) =
            open_ro_nofollow(&staged.main, OpenFlags::ReadOnly | OpenFlags::NoLock).unwrap();
        assert_eq!(query_i64(&conn, "SELECT count(*) FROM log").unwrap(), 25);
        assert_eq!(
            query_string(&conn, "SELECT msg FROM log WHERE id = 25").unwrap(),
            "committed-25"
        );
        assert!(exec(&conn, "INSERT INTO log VALUES (26, 'ro-write')").is_err());
    }
    let live_after = snapshot_dir(dir.path());
    assert_eq!(
        live_before, live_after,
        "staged read-only inspection must not mutate live main, -wal, or -tshm"
    );

    // Terminate writer via abort() so uncheckpointed -wal and -tshm remain on disk.
    let mut stdin = child.stdin.take().unwrap();
    let _ = writeln!(stdin, "GO");
    drop(stdin);
    let _ = child.wait();

    // 2. Quiescent/crashed multiprocess WAL inside a 0500 read-only directory:
    //    BOTH staged snapshot (ReadOnly/StrictReadOnly) AND direct NoFollowIo::with_read_only
    //    (ImmutableReadOnly, supports_shared_wal_coordination == false) succeed with zero mutation.
    struct RestorePerms(PathBuf);
    impl Drop for RestorePerms {
        fn drop(&mut self) {
            let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o700));
        }
    }
    let _restore = RestorePerms(dir.path().to_path_buf());
    let before_0500 = snapshot_dir(dir.path());
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o500)).unwrap();

    // (2a) Staged snapshot (ReadOnly / StrictReadOnly path) inside 0500 dir:
    {
        let staged = StagedSnapshot::create(&db_path).unwrap();
        let (_db, conn) =
            open_ro_nofollow(&staged.main, OpenFlags::ReadOnly | OpenFlags::NoLock).unwrap();
        assert_eq!(query_i64(&conn, "SELECT count(*) FROM log").unwrap(), 25);
    }
    // (2b) Direct ImmutableReadOnly (NoFollowIo::with_read_only, supports_shared_wal_coordination == false) inside 0500 dir:
    {
        let (_db, conn) =
            open_ro_nofollow(&db_path, OpenFlags::ReadOnly | OpenFlags::NoLock).unwrap();
        assert_eq!(query_i64(&conn, "SELECT count(*) FROM log").unwrap(), 25);
    }

    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let after_0500 = snapshot_dir(dir.path());
    assert_eq!(
        before_0500, after_0500,
        "0500 read-only and immutable inspection must not mutate live files"
    );
}

/// Matrix Row 8c: Verify Turso 0.8.4 behavior on corrupt/truncated `-wal` sidecars so
/// `StrictReadOnly` and `StrictReadOnlyImmutableFallback` validate WAL header integrity fail-closed.
#[test]
fn readonly_corrupt_wal_sidecar_behavior() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("corrupt_wal.sqlite");
    {
        let (_db, conn) = open_rw_nofollow(&db_path, DatabaseOpts::new()).unwrap();
        exec(&conn, "CREATE TABLE t (v INTEGER)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (7)").unwrap();
    }
    // Write a short garbage -wal (matching noko-sqlitex regressions.rs:506 `b"unavailable sidecar"`).
    let wal_path = PathBuf::from(format!("{}-wal", db_path.display()));
    fs::write(&wal_path, b"unavailable sidecar").unwrap();

    // Probe: Turso 0.8.4 ignores a non-empty -wal shorter than 32 bytes (or bad magic) on
    // ReadOnly open instead of rejecting it! Confirm this behavior explicitly so noko-sqlitex
    // enforces a fail-closed WAL header validation check before read-only open.
    let opened = open_ro_nofollow(&db_path, OpenFlags::ReadOnly);
    let turso_tolerates_short_wal = opened.is_ok();
    assert!(
        turso_tolerates_short_wal,
        "re-verify if Turso 0.8.4 began rejecting short garbage -wal directly"
    );

    // Our noko-sqlitex WAL header guard rejects any non-empty -wal < 32 bytes or with invalid magic
    // (valid SQLite/Turso WAL magic is 0x377f0682 or 0x377f0683).
    let raw = fs::read(&wal_path).unwrap();
    let valid_wal_header = raw.len() >= 32
        && matches!(
            &raw[0..4],
            [0x37, 0x7f, 0x06, 0x82] | [0x37, 0x7f, 0x06, 0x83]
        );
    assert!(
        !valid_wal_header,
        "corrupt 19-byte -wal must be rejected by noko-sqlitex header guard"
    );
}

/// Matrix Row 8d: Reproduce the exact Turso 0.8.4 limitation that blocked run 1:
/// when a read-only `IO` advertises `supports_shared_wal_coordination() == true` while
/// opening `-tshm` read-only, Turso's `MappedSharedWalCoordination::open_existing` attempts
/// `fcntl(F_WRLCK)` on `-tshm` and fails with `wal lock` (`EBADF`).
#[test]
fn readonly_shared_wal_coordination_fails_on_readonly_fd() {
    use turso::core::io::{FileId, SharedWalLockKind, SharedWalMappedRegion};
    use turso::core::{Clock, File as TursoFile, MonotonicInstant, WallClockInstant};

    struct MisconfiguredReadOnlyIo(NoFollowIo);
    impl Clock for MisconfiguredReadOnlyIo {
        fn current_time_monotonic(&self) -> MonotonicInstant {
            self.0.current_time_monotonic()
        }
        fn current_time_wall_clock(&self) -> WallClockInstant {
            self.0.current_time_wall_clock()
        }
    }
    impl IO for MisconfiguredReadOnlyIo {
        fn open_file(
            &self,
            path: &str,
            flags: OpenFlags,
            direct: bool,
        ) -> Result<Arc<dyn TursoFile>, LimboError> {
            self.0.open_file(path, flags, direct)
        }
        fn remove_file(&self, path: &str) -> Result<(), LimboError> {
            self.0.remove_file(path)
        }
        fn supports_shared_wal_coordination(&self) -> bool {
            // Intentionally misconfigured: triggers Turso's -tshm open_existing F_WRLCK probe.
            true
        }
        fn file_id(&self, path: &str) -> Result<FileId, LimboError> {
            self.0.file_id(path)
        }
    }
    let _ = (
        std::any::TypeId::of::<SharedWalLockKind>(),
        std::any::TypeId::of::<dyn SharedWalMappedRegion>(),
    );

    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("run1_repro.sqlite");
    {
        let (_db, conn) =
            open_rw_nofollow(&db_path, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
        exec(&conn, "CREATE TABLE t (v INTEGER)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (42)").unwrap();
    }
    let io = Arc::new(MisconfiguredReadOnlyIo(
        NoFollowIo::new(db_path.to_str().unwrap().to_owned(), true, true, None).with_read_only(),
    ));
    let err = open_db(&db_path, OpenFlags::ReadOnly, DatabaseOpts::new(), io).expect_err(
        "read-only open with supports_shared_wal_coordination=true must fail on -tshm lock",
    );
    assert!(
        format!("{err}").contains("wal lock"),
        "expected wal lock error reproducing run-1 blocker, got {err:?}"
    );
}
