//! Shared helpers, staged read-only snapshot builder, and deterministic fault-injection IO
//! for the `turso_compat` probe suite.
use noko_fsafe::shared_wal;
use noko_sqlitex::turso::NoFollowIo;
use std::fs;
use std::io::{self, Read};
use std::num::NonZero;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use turso::core::io::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion};
use turso::core::{
    Buffer, Clock, Completion, Connection, Database, DatabaseOpts, File as TursoFile, IO,
    LimboError, MemoryIO, MonotonicInstant, OpenFlags, OpenOptions, SqliteDialect, Value,
    WallClockInstant,
};

pub fn open_db(
    path: &Path,
    flags: OpenFlags,
    opts: DatabaseOpts,
    io: Arc<dyn IO>,
) -> Result<Arc<Database>, LimboError> {
    let path_str = path.to_str().expect("valid utf-8 path");
    Database::open_file_with_flags(io, path_str, flags, opts, None, Arc::new(SqliteDialect))
}

pub fn open_rw_nofollow(
    path: &Path,
    opts: DatabaseOpts,
) -> Result<(Arc<Database>, Arc<Connection>), LimboError> {
    let io = Arc::new(NoFollowIo::new(
        path.to_str().unwrap().to_owned(),
        true,
        false,
        None,
    ));
    let db = open_db(path, OpenFlags::Create, opts, io)?;
    let conn = db.connect()?;
    Ok((db, conn))
}

pub fn open_ro_nofollow(
    path: &Path,
    flags: OpenFlags,
) -> Result<(Arc<Database>, Arc<Connection>), LimboError> {
    let io = Arc::new(
        NoFollowIo::new(path.to_str().unwrap().to_owned(), true, true, None).with_read_only(),
    );
    let db = open_db(path, flags, DatabaseOpts::new(), io)?;
    let conn = db.connect()?;
    Ok((db, conn))
}

pub fn exec(conn: &Arc<Connection>, sql: &str) -> Result<(), LimboError> {
    conn.execute(sql)
}

pub fn exec_batch(conn: &Arc<Connection>, sql: &str) -> Result<(), LimboError> {
    conn.prepare_execute_batch(sql)
}

pub fn query_rows(conn: &Arc<Connection>, sql: &str) -> Result<Vec<Vec<Value>>, LimboError> {
    let Some(mut stmt) = conn.query(sql)? else {
        return Ok(Vec::new());
    };
    let mut rows = Vec::new();
    stmt.run_with_row_callback(|row| {
        rows.push(row.get_values().cloned().collect());
        Ok(())
    })?;
    Ok(rows)
}

pub fn query_rows_bound(
    conn: &Arc<Connection>,
    sql: &str,
    params: &[Value],
) -> Result<Vec<Vec<Value>>, LimboError> {
    let mut stmt = conn.prepare(sql)?;
    for (idx, val) in params.iter().enumerate() {
        let pos = NonZero::new(idx + 1).expect("1-based bind index");
        stmt.bind_at(pos, val.clone())?;
    }
    let mut rows = Vec::new();
    stmt.run_with_row_callback(|row| {
        rows.push(row.get_values().cloned().collect());
        Ok(())
    })?;
    Ok(rows)
}

pub fn query_i64(conn: &Arc<Connection>, sql: &str) -> Result<i64, LimboError> {
    let rows = query_rows(conn, sql)?;
    match rows.first().and_then(|r| r.first()) {
        Some(Value::Numeric(turso::core::Numeric::Integer(v))) => Ok(*v),
        other => Err(LimboError::InternalError(format!(
            "expected integer row from `{sql}`, got {other:?}"
        ))),
    }
}

pub fn query_string(conn: &Arc<Connection>, sql: &str) -> Result<String, LimboError> {
    let rows = query_rows(conn, sql)?;
    match rows.first().and_then(|r| r.first()) {
        Some(Value::Text(t)) => Ok(t.as_str().to_owned()),
        other => Err(LimboError::InternalError(format!(
            "expected text row from `{sql}`, got {other:?}"
        ))),
    }
}

pub fn checkpoint_truncate(conn: &Arc<Connection>) -> Result<(i64, i64, i64), LimboError> {
    let rows = query_rows(conn, "PRAGMA wal_checkpoint(TRUNCATE)")?;
    let row = rows
        .first()
        .ok_or_else(|| LimboError::InternalError("missing wal_checkpoint row".into()))?;
    let as_i64 = |v: &Value| match v {
        Value::Numeric(turso::core::Numeric::Integer(n)) => Ok(*n),
        other => Err(LimboError::InternalError(format!(
            "expected int in checkpoint row, got {other:?}"
        ))),
    };
    Ok((as_i64(&row[0])?, as_i64(&row[1])?, as_i64(&row[2])?))
}

pub fn snapshot_dir(dir: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut entries: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|entry| {
            let path = entry.unwrap().path();
            (path.clone(), fs::read(&path).unwrap())
        })
        .collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    entries
}

pub fn read_file_bytes_if_exists(path: &Path) -> Vec<u8> {
    fs::read(path).unwrap_or_default()
}

pub fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    !needle.is_empty() && haystack.windows(needle.len()).any(|w| w == needle)
}

pub fn append_os_suffix(base: &Path, suffix: &str) -> PathBuf {
    let mut os = base.as_os_str().to_os_string();
    os.push(suffix);
    PathBuf::from(os)
}

pub fn has_valid_wal_header(raw: &[u8]) -> bool {
    raw.len() >= 32
        && matches!(
            &raw[0..4],
            [0x37, 0x7f, 0x06, 0x82] | [0x37, 0x7f, 0x06, 0x83]
        )
}

static NEXT_SNAPSHOT_ID: AtomicU64 = AtomicU64::new(1);

/// Pure in-memory read-only `IO` backed by verified RAM buffers (`main` + optional `-wal`),
/// creating zero named staging files on disk (immune to held-reader disk leakage and `SIGABRT`
/// remnants) and disabling shared-WAL coordination so live `-tshm` is never opened or locked.
/// Each instance allocates a monotonic process-unique `snapshot_id` (unique virtual path and
/// unique `FileId`) and opens via `Database::do_open` (bypassing Turso's process-wide
/// `DATABASE_MANAGER` cache) so overlapping snapshots never collide across sources or generations.
pub struct ReadOnlyMemorySnapshotIo {
    snapshot_id: u64,
    main_key: String,
    wal_key: String,
    main_bytes: Arc<Vec<u8>>,
    wal_bytes: Option<Arc<Vec<u8>>>,
}

impl ReadOnlyMemorySnapshotIo {
    pub fn new(main_bytes: Vec<u8>, wal_bytes: Option<Vec<u8>>) -> Self {
        let snapshot_id = NEXT_SNAPSHOT_ID.fetch_add(1, Ordering::Relaxed);
        let main_key = format!("noko-mem-snapshot-{snapshot_id}.db");
        let wal_key = format!("{main_key}-wal");
        Self {
            snapshot_id,
            main_key,
            wal_key,
            main_bytes: Arc::new(main_bytes),
            wal_bytes: wal_bytes.filter(|b| !b.is_empty()).map(Arc::new),
        }
    }

    pub fn open_isolated(self) -> Result<(Arc<Database>, Arc<Connection>), LimboError> {
        let main_key = self.main_key.clone();
        let io: Arc<dyn IO> = Arc::new(self);
        let options = OpenOptions::new(Arc::new(SqliteDialect))
            .flags(OpenFlags::ReadOnly | OpenFlags::NoLock)
            .db_opts(DatabaseOpts::new());
        let db = Database::do_open(io, &main_key, options)?;
        let conn = db.connect()?;
        Ok((db, conn))
    }
}

impl Clock for ReadOnlyMemorySnapshotIo {
    fn current_time_monotonic(&self) -> MonotonicInstant {
        MonotonicInstant::now()
    }
    fn current_time_wall_clock(&self) -> WallClockInstant {
        WallClockInstant::now()
    }
}

struct MemReadOnlyFile {
    bytes: Arc<Vec<u8>>,
}

impl TursoFile for MemReadOnlyFile {
    fn lock_file(&self, _exclusive: bool) -> Result<(), LimboError> {
        Ok(())
    }
    fn unlock_file(&self) -> Result<(), LimboError> {
        Ok(())
    }
    fn pread(&self, pos: u64, c: Completion) -> Result<Completion, LimboError> {
        let buf = c.as_read().buf().as_mut_slice();
        let start = usize::try_from(pos).unwrap_or(self.bytes.len());
        let avail = self.bytes.len().saturating_sub(start);
        let to_copy = buf.len().min(avail);
        if to_copy > 0 {
            buf[..to_copy].copy_from_slice(&self.bytes[start..start + to_copy]);
        }
        c.complete(i32::try_from(to_copy).unwrap());
        Ok(c)
    }
    fn pwrite(
        &self,
        _pos: u64,
        _buffer: Arc<Buffer>,
        _c: Completion,
    ) -> Result<Completion, LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn sync(&self, _c: Completion, _sync_type: FileSyncType) -> Result<Completion, LimboError> {
        Err(LimboError::ReadOnly)
    }
    fn size(&self) -> Result<u64, LimboError> {
        Ok(self.bytes.len() as u64)
    }
    fn truncate(&self, _len: u64, _c: Completion) -> Result<Completion, LimboError> {
        Err(LimboError::ReadOnly)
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

impl IO for ReadOnlyMemorySnapshotIo {
    fn open_file(
        &self,
        path: &str,
        _flags: OpenFlags,
        _direct: bool,
    ) -> Result<Arc<dyn TursoFile>, LimboError> {
        if path == self.main_key {
            Ok(Arc::new(MemReadOnlyFile {
                bytes: Arc::clone(&self.main_bytes),
            }))
        } else if path == self.wal_key {
            match &self.wal_bytes {
                Some(bytes) => Ok(Arc::new(MemReadOnlyFile {
                    bytes: Arc::clone(bytes),
                })),
                None => Err(turso::core::io_error(
                    io::Error::from(io::ErrorKind::NotFound),
                    "open",
                )),
            }
        } else {
            Err(turso::core::io_error(
                io::Error::from(io::ErrorKind::NotFound),
                "open",
            ))
        }
    }

    fn open_shared_wal_file(&self, _path: &str) -> Result<Arc<dyn TursoFile>, LimboError> {
        Err(LimboError::ReadOnly)
    }

    fn remove_file(&self, _path: &str) -> Result<(), LimboError> {
        Err(LimboError::ReadOnly)
    }

    fn supports_shared_wal_coordination(&self) -> bool {
        false
    }

    fn file_id(&self, path: &str) -> Result<FileId, LimboError> {
        if path == self.main_key {
            Ok(FileId {
                dev: u64::MAX,
                ino: self.snapshot_id.wrapping_mul(2),
            })
        } else if path == self.wal_key && self.wal_bytes.is_some() {
            Ok(FileId {
                dev: u64::MAX,
                ino: self.snapshot_id.wrapping_mul(2) | 1,
            })
        } else {
            Err(turso::core::io_error(
                io::Error::from(io::ErrorKind::NotFound),
                "file_id",
            ))
        }
    }
}

/// Coherent in-memory snapshot of `[main, -wal]` (excluding `-tshm`/`-shm`), verified stable
/// via checked fallible allocation on pass 1 and fixed 64 KiB bounded-scratch byte-equality
/// verification on pass 2 across both `main` and `-wal` without writing any named staging files
/// to disk. Uses lossless native `OsString` path bytes.
pub struct MemoryReadSnapshot {
    pub main_bytes: Vec<u8>,
    pub wal_bytes: Option<Vec<u8>>,
}

const VERIFY_SCRATCH_BYTES: usize = 64 * 1024;

impl MemoryReadSnapshot {
    pub fn capture(live_main: &Path) -> io::Result<Self> {
        Self::capture_with_budget(live_main, None)
    }

    pub fn capture_with_budget(live_main: &Path, max_bytes: Option<usize>) -> io::Result<Self> {
        for attempt in 0..16 {
            match Self::try_capture_once_with_hook(live_main, max_bytes, None) {
                Ok(snapshot) => return Ok(snapshot),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && attempt < 15 => {
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                Err(e) => return Err(e),
            }
        }
        unreachable!()
    }

    pub fn try_capture_once_with_hook(
        live_main: &Path,
        max_bytes: Option<usize>,
        after_pre_read: Option<&dyn Fn()>,
    ) -> io::Result<Self> {
        let live_wal = append_os_suffix(live_main, "-wal");
        let mut remaining_budget = max_bytes.unwrap_or(usize::MAX);

        let (m_id, m_bytes) = read_regular_nofollow_checked(live_main, &mut remaining_budget)?;
        let wal_pre = match read_regular_nofollow_checked(&live_wal, &mut remaining_budget) {
            Ok((w_id, w_bytes)) => {
                if !w_bytes.is_empty() && !has_valid_wal_header(&w_bytes) {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "corrupt WAL header",
                    ));
                }
                Some((w_id, w_bytes))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(e) => return Err(e),
        };
        if let Some(hook) = after_pre_read {
            hook();
        }
        // Pass 2: verify live main + -wal are byte-identical using a fixed 64 KiB scratch buffer
        // (zero buffer duplication; detects checkpoint/reset, growth, and absent -> present WAL).
        let mut scratch = vec![0_u8; VERIFY_SCRATCH_BYTES];
        if !verify_regular_nofollow_bounded(live_main, m_id, &m_bytes, &mut scratch)? {
            return Err(io::Error::new(
                io::ErrorKind::WouldBlock,
                "concurrent main mutation during memory snapshot capture",
            ));
        }
        let wal_unchanged = match &wal_pre {
            Some((w_id, w_bytes)) => {
                verify_regular_nofollow_bounded(&live_wal, *w_id, w_bytes, &mut scratch)?
            }
            None => match shared_wal::open_nofollow(&live_wal, false, false) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => true,
                Ok(_) => false,
                Err(e) => return Err(e),
            },
        };
        if wal_unchanged {
            Ok(Self {
                main_bytes: m_bytes,
                wal_bytes: wal_pre.map(|(_, b)| b).filter(|b| !b.is_empty()),
            })
        } else {
            Err(io::Error::new(
                io::ErrorKind::WouldBlock,
                "concurrent WAL mutation during memory snapshot capture",
            ))
        }
    }

    pub fn open_readonly(self) -> Result<(Arc<Database>, Arc<Connection>), LimboError> {
        ReadOnlyMemorySnapshotIo::new(self.main_bytes, self.wal_bytes).open_isolated()
    }
}

fn read_regular_nofollow_checked(
    path: &Path,
    remaining_budget: &mut usize,
) -> io::Result<((u64, u64, u64), Vec<u8>)> {
    let mut file = shared_wal::open_nofollow(path, false, false)?;
    let meta = file.metadata()?;
    let expected_len = usize::try_from(meta.len()).map_err(|_| {
        io::Error::new(
            io::ErrorKind::OutOfMemory,
            "file length exceeds address space",
        )
    })?;
    if expected_len > *remaining_budget {
        return Err(io::Error::new(
            io::ErrorKind::OutOfMemory,
            "snapshot capture exceeds memory budget",
        ));
    }
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(expected_len).map_err(|_| {
        io::Error::new(
            io::ErrorKind::OutOfMemory,
            "snapshot buffer allocation refused",
        )
    })?;
    let mut chunk = [0_u8; VERIFY_SCRATCH_BYTES];
    loop {
        let n = file.read(&mut chunk)?;
        if n == 0 {
            break;
        }
        if bytes.len().saturating_add(n) > expected_len {
            // File grew during capture -> treat as retriable concurrent mutation without unbounded growth.
            return Err(io::Error::new(
                io::ErrorKind::WouldBlock,
                "file grew during snapshot capture",
            ));
        }
        bytes.extend_from_slice(&chunk[..n]);
    }
    if bytes.len() != expected_len {
        return Err(io::Error::new(
            io::ErrorKind::WouldBlock,
            "file shrank during snapshot capture",
        ));
    }
    *remaining_budget = remaining_budget.saturating_sub(bytes.len());
    Ok(((meta.dev(), meta.ino(), meta.len()), bytes))
}

fn verify_regular_nofollow_bounded(
    path: &Path,
    expected_id: (u64, u64, u64),
    expected_bytes: &[u8],
    scratch: &mut [u8],
) -> io::Result<bool> {
    let mut file = match shared_wal::open_nofollow(path, false, false) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    let meta = file.metadata()?;
    if (meta.dev(), meta.ino(), meta.len()) != expected_id {
        return Ok(false);
    }
    let mut offset = 0_usize;
    loop {
        let n = file.read(scratch)?;
        if n == 0 {
            break;
        }
        let end = offset.saturating_add(n);
        if end > expected_bytes.len() || scratch[..n] != expected_bytes[offset..end] {
            return Ok(false);
        }
        offset = end;
    }
    Ok(offset == expected_bytes.len())
}

/// Deterministic fault-injection and sync-recording IO wrapping `NoFollowIo` (with optional
/// `MemoryIO` routing for `etilqs_*` temp files like `BoundIo`).
#[derive(Default)]
pub struct FaultPlan {
    pub memory_temp_files: bool,
    pub fail_pwrite_suffix: Option<(String, usize)>,
    pub fail_pread_suffix: Option<(String, usize)>,
    pub abort_on_pread_suffix: Option<(String, usize)>,
    pub fail_truncate_suffix: Option<(String, usize)>,
    pub fail_next_truncate_armed: AtomicBool,
    pub abort_after_sync_before_pwrite: Option<(String, String)>,
    pub abort_after_pwrite_before_sync: Option<String>,
    pub record_sync_order: bool,
    pub pwrite_hits: AtomicUsize,
    pub pread_hits: AtomicUsize,
    pub truncate_hits: AtomicUsize,
    pub trigger_seen: AtomicBool,
    pub sync_order: Mutex<Vec<String>>,
}

pub struct FaultIo {
    inner: Arc<NoFollowIo>,
    memory: Arc<MemoryIO>,
    pub plan: Arc<FaultPlan>,
}

impl FaultIo {
    pub fn new(main_path: &Path, plan: Arc<FaultPlan>) -> Self {
        Self {
            inner: Arc::new(NoFollowIo::new(
                main_path.to_str().unwrap().to_owned(),
                true,
                false,
                None,
            )),
            memory: Arc::new(MemoryIO::new()),
            plan,
        }
    }

    pub fn new_readonly(main_path: &Path, plan: Arc<FaultPlan>) -> Self {
        Self {
            inner: Arc::new(
                NoFollowIo::new(main_path.to_str().unwrap().to_owned(), true, true, None)
                    .with_read_only(),
            ),
            memory: Arc::new(MemoryIO::new()),
            plan,
        }
    }
}

impl Clock for FaultIo {
    fn current_time_monotonic(&self) -> MonotonicInstant {
        self.inner.current_time_monotonic()
    }
    fn current_time_wall_clock(&self) -> WallClockInstant {
        self.inner.current_time_wall_clock()
    }
}

impl IO for FaultIo {
    fn open_file(
        &self,
        path: &str,
        flags: OpenFlags,
        direct: bool,
    ) -> Result<Arc<dyn TursoFile>, LimboError> {
        if self.plan.memory_temp_files
            && (path.contains("etilqs_") || path.contains("tursodb_temp_file"))
        {
            return self.memory.open_file(path, flags, direct);
        }
        let file = self.inner.open_file(path, flags, direct)?;
        Ok(Arc::new(FaultFile {
            path: path.to_owned(),
            inner: file,
            plan: Arc::clone(&self.plan),
        }))
    }

    fn open_shared_wal_file(&self, path: &str) -> Result<Arc<dyn TursoFile>, LimboError> {
        self.inner.open_shared_wal_file(path)
    }

    fn remove_file(&self, path: &str) -> Result<(), LimboError> {
        if self.plan.memory_temp_files
            && (path.contains("etilqs_") || path.contains("tursodb_temp_file"))
        {
            return self.memory.remove_file(path);
        }
        self.inner.remove_file(path)
    }

    fn supports_shared_wal_coordination(&self) -> bool {
        self.inner.supports_shared_wal_coordination()
    }

    fn file_id(&self, path: &str) -> Result<FileId, LimboError> {
        self.inner.file_id(path)
    }
}

struct FaultFile {
    path: String,
    inner: Arc<dyn TursoFile>,
    plan: Arc<FaultPlan>,
}

impl TursoFile for FaultFile {
    fn lock_file(&self, exclusive: bool) -> Result<(), LimboError> {
        self.inner.lock_file(exclusive)
    }
    fn unlock_file(&self) -> Result<(), LimboError> {
        self.inner.unlock_file()
    }
    fn pread(&self, pos: u64, c: Completion) -> Result<Completion, LimboError> {
        if let Some((ref suffix, target)) = self.plan.abort_on_pread_suffix
            && self.path.ends_with(suffix)
        {
            let hit = self.plan.pread_hits.fetch_add(1, Ordering::SeqCst) + 1;
            if hit == target {
                std::process::abort();
            }
        }
        if let Some((ref suffix, target)) = self.plan.fail_pread_suffix
            && self.path.ends_with(suffix)
        {
            let hit = self.plan.pread_hits.fetch_add(1, Ordering::SeqCst) + 1;
            if hit == target {
                return Err(turso::core::io_error(
                    io::Error::other("injected pread failure"),
                    "pread",
                ));
            }
        }
        self.inner.pread(pos, c)
    }
    fn pwrite(
        &self,
        pos: u64,
        buffer: Arc<Buffer>,
        c: Completion,
    ) -> Result<Completion, LimboError> {
        if let Some((ref _synced, ref target_suffix)) = self.plan.abort_after_sync_before_pwrite
            && self.plan.trigger_seen.load(Ordering::SeqCst)
            && self.path.ends_with(target_suffix)
        {
            std::process::abort();
        }
        if let Some((ref suffix, target)) = self.plan.fail_pwrite_suffix
            && self.path.ends_with(suffix)
        {
            let hit = self.plan.pwrite_hits.fetch_add(1, Ordering::SeqCst) + 1;
            if hit == target {
                return Err(turso::core::io_error(
                    io::Error::other("injected pwrite failure"),
                    "pwrite",
                ));
            }
        }
        let res = self.inner.pwrite(pos, buffer, c);
        if let Some(ref target_suffix) = self.plan.abort_after_pwrite_before_sync
            && self.path.ends_with(target_suffix)
            && res.is_ok()
        {
            self.plan.trigger_seen.store(true, Ordering::SeqCst);
        }
        res
    }
    fn sync(&self, c: Completion, sync_type: FileSyncType) -> Result<Completion, LimboError> {
        if let Some(ref target_suffix) = self.plan.abort_after_pwrite_before_sync
            && self.plan.trigger_seen.load(Ordering::SeqCst)
            && self.path.ends_with(target_suffix)
        {
            std::process::abort();
        }
        let res = self.inner.sync(c, sync_type);
        if res.is_ok() {
            if self.plan.record_sync_order
                && let Some(name) = Path::new(&self.path).file_name().and_then(|n| n.to_str())
            {
                self.plan.sync_order.lock().unwrap().push(name.to_owned());
            }
            if let Some((ref synced_suffix, _)) = self.plan.abort_after_sync_before_pwrite
                && self.path.ends_with(synced_suffix)
            {
                self.plan.trigger_seen.store(true, Ordering::SeqCst);
            }
        }
        res
    }
    fn size(&self) -> Result<u64, LimboError> {
        self.inner.size()
    }
    fn truncate(&self, len: u64, c: Completion) -> Result<Completion, LimboError> {
        if self.plan.fail_next_truncate_armed.load(Ordering::SeqCst) && self.path.ends_with("-wal")
        {
            self.plan
                .fail_next_truncate_armed
                .store(false, Ordering::SeqCst);
            return Err(turso::core::io_error(
                io::Error::other("injected armed truncate failure"),
                "truncate",
            ));
        }
        if let Some((ref suffix, target)) = self.plan.fail_truncate_suffix
            && self.path.ends_with(suffix)
        {
            let hit = self.plan.truncate_hits.fetch_add(1, Ordering::SeqCst) + 1;
            if hit == target {
                return Err(turso::core::io_error(
                    io::Error::other("injected truncate failure"),
                    "truncate",
                ));
            }
        }
        self.inner.truncate(len, c)
    }
    fn shared_wal_lock_byte(
        &self,
        offset: u64,
        exclusive: bool,
        kind: SharedWalLockKind,
    ) -> Result<(), LimboError> {
        self.inner.shared_wal_lock_byte(offset, exclusive, kind)
    }
    fn shared_wal_try_lock_byte(
        &self,
        offset: u64,
        exclusive: bool,
        kind: SharedWalLockKind,
    ) -> Result<bool, LimboError> {
        self.inner.shared_wal_try_lock_byte(offset, exclusive, kind)
    }
    fn shared_wal_unlock_byte(
        &self,
        offset: u64,
        kind: SharedWalLockKind,
    ) -> Result<(), LimboError> {
        self.inner.shared_wal_unlock_byte(offset, kind)
    }
    fn shared_wal_set_len(&self, len: u64) -> Result<(), LimboError> {
        self.inner.shared_wal_set_len(len)
    }
    fn shared_wal_map(
        &self,
        offset: u64,
        len: usize,
    ) -> Result<Box<dyn SharedWalMappedRegion>, LimboError> {
        self.inner.shared_wal_map(offset, len)
    }
}
