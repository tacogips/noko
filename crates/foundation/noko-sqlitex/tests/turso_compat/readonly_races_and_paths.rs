//! Synchronized read-only checkpoint/WAL-appearance race probes (`D41-RO-WAL-LIVE-CONSISTENCY`)
//! and lossless native-path / sidecar mapping probes (`D41-NATIVE-PATH-PARITY`).
use crate::support::{
    MemoryReadSnapshot, append_os_suffix, checkpoint_truncate, contains_bytes, exec, open_db,
    open_rw_nofollow, query_i64, query_string, read_file_bytes_if_exists, snapshot_dir,
};
use noko_fsafe::shared_wal;
use std::fs;
use std::io::Write;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;
use turso::core::io::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion};
use turso::core::{
    Buffer, Clock, Completion, Database, DatabaseOpts, File as TursoFile, IO, LimboError,
    MonotonicInstant, OpenFlags, SqliteDialect, WallClockInstant,
};

fn wait_for_file(path: &Path) {
    for _ in 0..300 {
        if path.exists() {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    panic!("timed out waiting for signal file {}", path.display());
}

/// Matrix Row 8e: Synchronized multiprocess races covering (A) live checkpoint/WAL-reset during
/// read-only inspection and (B) absent/zero-length -> present WAL transition between pre-read and
/// post-verification. Verifies coherent committed rows, exclusion of uncommitted rows, retriable
/// race detection, and zero reader-side writes or sidecar creation.
#[test]
fn readonly_synchronized_checkpoint_and_wal_appearance_races() {
    const MODE_ENV: &str = "NOKO_TURSO_COMPAT_RACE_MODE";
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_RACE_DB";
    const READY_ENV: &str = "NOKO_TURSO_COMPAT_RACE_READY";
    const DONE_ENV: &str = "NOKO_TURSO_COMPAT_RACE_DONE";

    if let (Ok(mode), Ok(db), Ok(ready), Ok(done)) = (
        std::env::var(MODE_ENV),
        std::env::var(DB_ENV),
        std::env::var(READY_ENV),
        std::env::var(DONE_ENV),
    ) {
        let db_path = Path::new(&db);
        let (_db, conn) =
            open_rw_nofollow(db_path, DatabaseOpts::new().with_multiprocess_wal(true)).unwrap();
        exec(&conn, "PRAGMA wal_autocheckpoint = 0").unwrap();
        match mode.as_str() {
            "checkpoint_reset" => {
                exec(
                    &conn,
                    "CREATE TABLE entries (id INTEGER PRIMARY KEY, batch INTEGER NOT NULL)",
                )
                .unwrap();
                // Batch 1 (10 rows) committed in uncheckpointed WAL; uncommitted row 999 open.
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 1..=10 {
                    exec(&conn, &format!("INSERT INTO entries VALUES ({i}, 1)")).unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO entries VALUES (999, 99)").unwrap();
                fs::write(&ready, b"PHASE1").unwrap();

                // Wait for parent trigger, then roll back 999, commit Batch 2 (11..=20),
                // checkpoint/truncate WAL (resetting generation!), commit Batch 3 (21..=30)
                // into the fresh WAL, and open uncommitted row 1000.
                let mut line = String::new();
                let _ = std::io::stdin().read_line(&mut line);
                exec(&conn, "ROLLBACK").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 11..=20 {
                    exec(&conn, &format!("INSERT INTO entries VALUES ({i}, 2)")).unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
                assert_eq!(busy, 0);
                assert_eq!(log, ckpt);
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 21..=30 {
                    exec(&conn, &format!("INSERT INTO entries VALUES ({i}, 3)")).unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO entries VALUES (1000, 99)").unwrap();
                fs::write(&done, b"PHASE2").unwrap();

                let mut line2 = String::new();
                let _ = std::io::stdin().read_line(&mut line2);
                exec(&conn, "ROLLBACK").unwrap();
            }
            "wal_appearance" => {
                // Start with a clean checkpointed main DB and zero-length/absent WAL.
                exec(
                    &conn,
                    "CREATE TABLE entries (id INTEGER PRIMARY KEY, batch INTEGER NOT NULL)",
                )
                .unwrap();
                exec(&conn, "INSERT INTO entries VALUES (1, 1)").unwrap();
                let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
                assert_eq!(busy, 0);
                assert_eq!(log, ckpt);
                fs::write(&ready, b"EMPTY_WAL").unwrap();

                // Wait for reader hook (fired right after reader observed empty/absent WAL),
                // then populate WAL-only committed rows 2..=6 + open uncommitted row 999.
                let mut line = String::new();
                let _ = std::io::stdin().read_line(&mut line);
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                for i in 2..=6 {
                    exec(&conn, &format!("INSERT INTO entries VALUES ({i}, 2)")).unwrap();
                }
                exec(&conn, "COMMIT").unwrap();
                exec(&conn, "BEGIN IMMEDIATE").unwrap();
                exec(&conn, "INSERT INTO entries VALUES (999, 99)").unwrap();
                fs::write(&done, b"WAL_POPULATED").unwrap();

                let mut line2 = String::new();
                let _ = std::io::stdin().read_line(&mut line2);
                exec(&conn, "ROLLBACK").unwrap();
            }
            other => panic!("unknown race child mode: {other}"),
        }
        return;
    }

    let exe = std::env::current_exe().unwrap();
    let test_name =
        "readonly_races_and_paths::readonly_synchronized_checkpoint_and_wal_appearance_races";

    // Race A: Live checkpoint / WAL-reset transition synchronized with staged read-only inspection.
    {
        let dir = tempfile::tempdir().unwrap();
        let sig = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("race_ckpt.sqlite");
        let ready = sig.path().join("ready");
        let done = sig.path().join("done");

        let mut child = Command::new(&exe)
            .args(["--exact", test_name])
            .env(MODE_ENV, "checkpoint_reset")
            .env(DB_ENV, &db_path)
            .env(READY_ENV, &ready)
            .env(DONE_ENV, &done)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        wait_for_file(&ready);

        // Deterministic mid-capture checkpoint/reset race: hook triggers writer checkpoint + new WAL
        // right between pre-read and post-verify -> single-attempt capture MUST detect the race!
        let mut stdin = child.stdin.take().unwrap();
        let stdin_cell = std::cell::RefCell::new(Some(stdin));
        let done_clone = done.clone();
        let race_err = MemoryReadSnapshot::try_capture_once_with_hook(
            &db_path,
            Some(&|| {
                let mut s = stdin_cell.borrow_mut().take().unwrap();
                writeln!(s, "CHECKPOINT_NOW").unwrap();
                s.flush().unwrap();
                wait_for_file(&done_clone);
                *stdin_cell.borrow_mut() = Some(s);
            }),
        )
        .err()
        .expect("checkpoint/WAL-reset mid-capture must be detected as a retriable race");
        assert_eq!(race_err.kind(), std::io::ErrorKind::WouldBlock);

        // Retry after the race settles: must observe exact post-checkpoint committed rows (1..=30),
        // exclude uncommitted row 1000, pass integrity_check, and leave live dir byte-identical.
        let live_before = snapshot_dir(dir.path());
        let (_db, conn) = MemoryReadSnapshot::capture(&db_path)
            .unwrap()
            .open_readonly()
            .unwrap();
        assert_eq!(
            query_i64(&conn, "SELECT count(*) FROM entries").unwrap(),
            30
        );
        assert_eq!(
            query_i64(&conn, "SELECT count(*) FROM entries WHERE batch = 99").unwrap(),
            0
        );
        assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
        drop(conn);
        drop(_db);
        assert_eq!(
            live_before,
            snapshot_dir(dir.path()),
            "reader must not mutate live files or create sidecars"
        );

        stdin = stdin_cell.into_inner().unwrap();
        let _ = writeln!(stdin, "EXIT");
        drop(stdin);
        assert!(child.wait().unwrap().success());
    }

    // Race B: Absent/zero-length -> present WAL transition between pre-read and post-verify.
    {
        let dir = tempfile::tempdir().unwrap();
        let sig = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("race_appear.sqlite");
        let wal_path = append_os_suffix(&db_path, "-wal");
        let ready = sig.path().join("ready");
        let done = sig.path().join("done");

        let mut child = Command::new(&exe)
            .args(["--exact", test_name])
            .env(MODE_ENV, "wal_appearance")
            .env(DB_ENV, &db_path)
            .env(READY_ENV, &ready)
            .env(DONE_ENV, &done)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        wait_for_file(&ready);
        assert_eq!(
            fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0),
            0,
            "WAL must start empty/absent before race"
        );

        let mut stdin = child.stdin.take().unwrap();
        let stdin_cell = std::cell::RefCell::new(Some(stdin));
        let done_clone = done.clone();
        let race_err = MemoryReadSnapshot::try_capture_once_with_hook(
            &db_path,
            Some(&|| {
                let mut s = stdin_cell.borrow_mut().take().unwrap();
                writeln!(s, "POPULATE_WAL").unwrap();
                s.flush().unwrap();
                wait_for_file(&done_clone);
                *stdin_cell.borrow_mut() = Some(s);
            }),
        )
        .err()
        .expect("empty/absent -> present WAL transition mid-capture must be detected");
        assert_eq!(race_err.kind(), std::io::ErrorKind::WouldBlock);
        assert!(fs::metadata(&wal_path).unwrap().len() > 0);

        // Retry returns exact committed WAL-only rows (1..=6), excludes uncommitted 999,
        // and performs zero live-file mutation.
        let live_before = snapshot_dir(dir.path());
        let (_db, conn) = MemoryReadSnapshot::capture(&db_path)
            .unwrap()
            .open_readonly()
            .unwrap();
        assert_eq!(query_i64(&conn, "SELECT count(*) FROM entries").unwrap(), 6);
        assert_eq!(
            query_i64(&conn, "SELECT count(*) FROM entries WHERE batch = 99").unwrap(),
            0
        );
        assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
        drop(conn);
        drop(_db);
        assert_eq!(
            live_before,
            snapshot_dir(dir.path()),
            "reader must not mutate live files or create sidecars"
        );

        stdin = stdin_cell.into_inner().unwrap();
        let _ = writeln!(stdin, "EXIT");
        drop(stdin);
        assert!(child.wait().unwrap().success());
    }
}

/// Lossless native-path `IO` prototype mapping an injective ASCII logical key passed across
/// Turso's `&str` boundary back to exact raw OS path bytes for main + `-wal` / `-tshm` sidecars.
struct NativePathIo {
    logical_main: String,
    native_main: PathBuf,
    read_only: bool,
}

impl NativePathIo {
    fn new(native_main: PathBuf, read_only: bool) -> Self {
        let hex: String = native_main
            .as_os_str()
            .as_bytes()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let logical_main = match native_main.parent().and_then(|p| p.to_str()) {
            Some(parent) if !parent.is_empty() => format!("{parent}/.noko-native-{hex}"),
            _ => format!(".noko-native-{hex}"),
        };
        Self {
            logical_main,
            native_main,
            read_only,
        }
    }

    fn resolve(&self, requested: &str) -> PathBuf {
        if requested == self.logical_main {
            self.native_main.clone()
        } else if let Some(suffix) = requested.strip_prefix(&self.logical_main) {
            append_os_suffix(&self.native_main, suffix)
        } else {
            PathBuf::from(requested)
        }
    }
}

impl Clock for NativePathIo {
    fn current_time_monotonic(&self) -> MonotonicInstant {
        MonotonicInstant::now()
    }
    fn current_time_wall_clock(&self) -> WallClockInstant {
        WallClockInstant::now()
    }
}

struct NativeHostFile(std::fs::File);

impl TursoFile for NativeHostFile {
    fn lock_file(&self, exclusive: bool) -> Result<(), LimboError> {
        shared_wal::file_lock(&self.0, exclusive)
            .map_err(|e| LimboError::LockingError(e.to_string()))
    }
    fn unlock_file(&self) -> Result<(), LimboError> {
        shared_wal::file_unlock(&self.0).map_err(|e| turso::core::io_error(e, "unlock"))
    }
    fn pread(&self, pos: u64, c: Completion) -> Result<Completion, LimboError> {
        let buf = c.as_read().buf().as_mut_slice();
        let n = self
            .0
            .read_at(buf, pos)
            .map_err(|e| turso::core::io_error(e, "pread"))?;
        c.complete(i32::try_from(n).unwrap());
        Ok(c)
    }
    fn pwrite(
        &self,
        pos: u64,
        buffer: Arc<Buffer>,
        c: Completion,
    ) -> Result<Completion, LimboError> {
        let buf = buffer.as_slice();
        let n = self
            .0
            .write_at(buf, pos)
            .map_err(|e| turso::core::io_error(e, "pwrite"))?;
        c.complete(i32::try_from(n).unwrap());
        Ok(c)
    }
    fn sync(&self, c: Completion, sync_type: FileSyncType) -> Result<Completion, LimboError> {
        match sync_type {
            FileSyncType::Fsync => self.0.sync_all(),
            FileSyncType::FullFsync => shared_wal::full_fsync(&self.0),
        }
        .map_err(|e| turso::core::io_error(e, "sync"))?;
        c.complete(0);
        Ok(c)
    }
    fn size(&self) -> Result<u64, LimboError> {
        Ok(self
            .0
            .metadata()
            .map_err(|e| turso::core::io_error(e, "metadata"))?
            .len())
    }
    fn truncate(&self, len: u64, c: Completion) -> Result<Completion, LimboError> {
        self.0
            .set_len(len)
            .map_err(|e| turso::core::io_error(e, "truncate"))?;
        c.complete(0);
        Ok(c)
    }
    fn shared_wal_lock_byte(
        &self,
        _offset: u64,
        _exclusive: bool,
        _kind: SharedWalLockKind,
    ) -> Result<(), LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn shared_wal_try_lock_byte(
        &self,
        _offset: u64,
        _exclusive: bool,
        _kind: SharedWalLockKind,
    ) -> Result<bool, LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn shared_wal_unlock_byte(
        &self,
        _offset: u64,
        _kind: SharedWalLockKind,
    ) -> Result<(), LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn shared_wal_set_len(&self, _len: u64) -> Result<(), LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn shared_wal_map(
        &self,
        _offset: u64,
        _len: usize,
    ) -> Result<Box<dyn SharedWalMappedRegion>, LimboError> {
        Err(LimboError::ReadOnly)
    }
}

impl IO for NativePathIo {
    fn open_file(
        &self,
        path: &str,
        flags: OpenFlags,
        _direct: bool,
    ) -> Result<Arc<dyn TursoFile>, LimboError> {
        let resolved = self.resolve(path);
        let write = !self.read_only && !flags.contains(OpenFlags::ReadOnly);
        let create = write && flags.contains(OpenFlags::Create);
        let file = shared_wal::open_nofollow(&resolved, write, create)
            .map_err(|e| turso::core::io_error(e, "open"))?;
        Ok(Arc::new(NativeHostFile(file)))
    }
    fn remove_file(&self, path: &str) -> Result<(), LimboError> {
        if self.read_only {
            return Err(LimboError::ReadOnly);
        }
        fs::remove_file(self.resolve(path)).map_err(|e| turso::core::io_error(e, "remove"))
    }
    fn supports_shared_wal_coordination(&self) -> bool {
        false
    }
    fn file_id(&self, path: &str) -> Result<FileId, LimboError> {
        use std::os::unix::fs::MetadataExt;
        let meta =
            fs::symlink_metadata(self.resolve(path)).map_err(|e| turso::core::io_error(e, "id"))?;
        Ok(FileId {
            dev: meta.dev(),
            ino: meta.ino(),
        })
    }
}

/// Matrix Row 8f (`D41-NATIVE-PATH-PARITY`): Verifies lossless injective logical-key <->
/// native `PathBuf` + `OsString` sidecar resolution (`append_os_suffix`) across Turso's `&str`
/// IO boundary (without ever creating files at the logical key or using lossy UTF-8 conversion),
/// including uncheckpointed WAL reads via both `StagedSnapshot` and direct private-copy open.
#[test]
fn native_path_logical_key_and_sidecar_resolution() {
    let dir = tempfile::tempdir().unwrap();
    #[cfg(target_os = "linux")]
    let target = {
        use std::os::unix::ffi::OsStringExt;
        dir.path()
            .join(std::ffi::OsString::from_vec(vec![b'd', b'b', 0xff]))
    };
    #[cfg(not(target_os = "linux"))]
    let target = dir.path().join("db with # special % bytes");

    let target_wal = append_os_suffix(&target, "-wal");
    // 1. Write main + uncheckpointed WAL purely through the logical-key NativePathIo boundary.
    {
        let io = Arc::new(NativePathIo::new(target.clone(), false));
        let logical = io.logical_main.clone();
        let db = Database::open_file_with_flags(
            io,
            &logical,
            OpenFlags::Create,
            DatabaseOpts::new(),
            None,
            Arc::new(SqliteDialect),
        )
        .unwrap();
        let conn = db.connect().unwrap();
        exec(&conn, "PRAGMA wal_autocheckpoint = 0").unwrap();
        exec(&conn, "CREATE TABLE t (v INTEGER)").unwrap();
        exec(&conn, "INSERT INTO t VALUES (42)").unwrap();
        assert!(target.exists(), "must write to native main path");
        assert!(
            fs::metadata(&target_wal).unwrap().len() > 0,
            "must write to lossless native -wal sidecar"
        );
        assert!(
            !Path::new(&logical).exists(),
            "logical key must never materialize as a filesystem entry"
        );
    }

    // 2. Read back uncheckpointed WAL via both StagedSnapshot (clean ASCII staged names)
    //    and direct NativePathIo read-only open without mutating source files.
    let main_before = fs::read(&target).unwrap();
    let wal_before = fs::read(&target_wal).unwrap();

    // (a) MemoryReadSnapshot reads live native main + native -wal losslessly into RAM.
    {
        let (_db, conn) = MemoryReadSnapshot::capture(&target)
            .unwrap()
            .open_readonly()
            .unwrap();
        assert_eq!(query_i64(&conn, "SELECT v FROM t").unwrap(), 42);
    }
    // (b) Direct private-copy NativePathIo read-only open maps logical key + `-wal` losslessly.
    {
        let io = Arc::new(NativePathIo::new(target.clone(), true));
        let logical = io.logical_main.clone();
        let db = open_db(
            Path::new(&logical),
            OpenFlags::ReadOnly | OpenFlags::NoLock,
            DatabaseOpts::new(),
            io,
        )
        .unwrap();
        let conn = db.connect().unwrap();
        assert_eq!(query_i64(&conn, "SELECT v FROM t").unwrap(), 42);
    }

    assert_eq!(fs::read(&target).unwrap(), main_before);
    assert_eq!(fs::read(&target_wal).unwrap(), wal_before);
}

/// Matrix Row 8g (`D41-SNAPSHOT-PAYLOAD-LIFETIME`): Checkpointed sentinel database inspected by a
/// subprocess reader via `MemoryReadSnapshot` / `ReadOnlyMemorySnapshotIo`:
/// 1. While the reader pauses holding the materialized snapshot, ZERO named staging files exist
///    in `TMPDIR` or the source directory, source files are unmutated, and quiescent retention
///    scrubbing (`DELETE` + exclusive `VACUUM; wal_checkpoint(TRUNCATE)`) succeeds on the source
///    leaving zero sentinel bytes on disk.
/// 2. After the reader calls `std::process::abort()` (skipping `Drop`), ZERO staging files or
///    sentinel bytes survive anywhere in `TMPDIR` or the source directory.
#[test]
fn readonly_memory_snapshot_leaves_zero_disk_copy_on_hold_and_abort() {
    const DB_ENV: &str = "NOKO_TURSO_COMPAT_LIFETIME_DB";
    const READY_ENV: &str = "NOKO_TURSO_COMPAT_LIFETIME_READY";
    const SENTINEL: &str = "NOKO_SESSION_PAYLOAD_SENTINEL_9999_SECRET";

    if let (Ok(db_str), Ok(ready_str)) = (std::env::var(DB_ENV), std::env::var(READY_ENV)) {
        let (_db, conn) = MemoryReadSnapshot::capture(Path::new(&db_str))
            .unwrap()
            .open_readonly()
            .unwrap();
        assert_eq!(
            query_string(&conn, "SELECT body FROM messages WHERE id = 1").unwrap(),
            SENTINEL
        );
        fs::write(&ready_str, b"HELD").unwrap();
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
        // Reader still sees its own coherent snapshot in RAM, then aborts skipping Drop.
        assert_eq!(
            query_string(&conn, "SELECT body FROM messages WHERE id = 1").unwrap(),
            SENTINEL
        );
        std::process::abort();
    }

    let db_dir = tempfile::tempdir().unwrap();
    let staging_watch = tempfile::tempdir().unwrap();
    let sig_dir = tempfile::tempdir().unwrap();
    let db_path = db_dir.path().join("session.sqlite");
    let wal_path = append_os_suffix(&db_path, "-wal");
    let ready_file = sig_dir.path().join("ready");

    // Seed a checkpointed database (zero-length WAL) containing the sentinel payload.
    {
        let (_db, conn) =
            open_rw_nofollow(&db_path, DatabaseOpts::new().with_vacuum(true)).unwrap();
        exec(
            &conn,
            "CREATE TABLE messages (id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
        )
        .unwrap();
        exec(
            &conn,
            &format!("INSERT INTO messages VALUES (1, '{SENTINEL}')"),
        )
        .unwrap();
        let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
        assert_eq!(busy, 0);
        assert_eq!(log, ckpt);
    }
    assert_eq!(fs::metadata(&wal_path).map(|m| m.len()).unwrap_or(0), 0);
    assert!(contains_bytes(
        &fs::read(&db_path).unwrap(),
        SENTINEL.as_bytes()
    ));

    let source_before = snapshot_dir(db_dir.path());
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "readonly_races_and_paths::readonly_memory_snapshot_leaves_zero_disk_copy_on_hold_and_abort",
        ])
        .env(DB_ENV, &db_path)
        .env(READY_ENV, &ready_file)
        .env("TMPDIR", staging_watch.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    wait_for_file(&ready_file);

    // 1. While reader is paused holding the snapshot: zero staging files in TMPDIR, zero live mutation.
    assert!(
        fs::read_dir(staging_watch.path()).unwrap().next().is_none(),
        "MemoryReadSnapshot must not create any named staging file in TMPDIR while held"
    );
    assert_eq!(
        source_before,
        snapshot_dir(db_dir.path()),
        "reader must not mutate live source files or create sidecars"
    );

    // 2. Quiescent physical scrub succeeds on source while snapshot reader is alive, erasing all
    //    on-disk sentinel bytes from source main and -wal.
    {
        let (_db, conn) =
            open_rw_nofollow(&db_path, DatabaseOpts::new().with_vacuum(true)).unwrap();
        exec(&conn, "DELETE FROM messages").unwrap();
        exec(&conn, "VACUUM").unwrap();
        let (busy, log, ckpt) = checkpoint_truncate(&conn).unwrap();
        assert_eq!(busy, 0);
        assert_eq!(log, ckpt);
        assert_eq!(query_string(&conn, "PRAGMA integrity_check").unwrap(), "ok");
    }
    assert!(!contains_bytes(
        &read_file_bytes_if_exists(&db_path),
        SENTINEL.as_bytes()
    ));
    assert!(!contains_bytes(
        &read_file_bytes_if_exists(&wal_path),
        SENTINEL.as_bytes()
    ));
    assert!(fs::read_dir(staging_watch.path()).unwrap().next().is_none());

    // 3. Signal reader to abort (skipping Drop): zero staging files or sentinel bytes survive.
    let mut stdin = child.stdin.take().unwrap();
    let _ = writeln!(stdin, "ABORT_NOW");
    drop(stdin);
    let status = child.wait().unwrap();
    assert!(!status.success(), "child reader must terminate via abort()");
    assert!(
        fs::read_dir(staging_watch.path()).unwrap().next().is_none(),
        "aborted reader must leave zero surviving staging files in TMPDIR"
    );
    assert!(!contains_bytes(
        &read_file_bytes_if_exists(&db_path),
        SENTINEL.as_bytes()
    ));
    assert!(!contains_bytes(
        &read_file_bytes_if_exists(&wal_path),
        SENTINEL.as_bytes()
    ));
}
