//! Pure-RAM, read-only database snapshots.
use super::{SqliteOptions, SqlitexError};
use ::turso::core::io::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion};
use ::turso::core::{
    Buffer, Clock, Completion, Connection, Database, DatabaseOpts, File as TursoFile, IO,
    LimboError, MonotonicInstant, OpenFlags, OpenOptions, SqliteDialect, WallClockInstant,
};
use noko_fsafe::shared_wal;
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

fn has_valid_wal_header(raw: &[u8]) -> bool {
    raw.len() >= 32
        && matches!(
            &raw[..4],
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
    main_bytes: Arc<Zeroizing<Vec<u8>>>,
    wal_bytes: Option<Arc<Zeroizing<Vec<u8>>>>,
}

impl ReadOnlyMemorySnapshotIo {
    pub fn from_bytes(
        main_bytes: Vec<u8>,
        wal_bytes: Option<Vec<u8>>,
    ) -> Result<Self, SqlitexError> {
        let main_bytes = Zeroizing::new(main_bytes);
        let wal_bytes = wal_bytes.map(Zeroizing::new);
        if wal_bytes
            .as_ref()
            .is_some_and(|b| !b.is_empty() && !has_valid_wal_header(b))
        {
            return Err(SqlitexError::CantOpen("corrupt WAL header".into()));
        }
        Self::from_zeroizing(main_bytes, wal_bytes)
    }

    fn from_zeroizing(
        main_bytes: Zeroizing<Vec<u8>>,
        wal_bytes: Option<Zeroizing<Vec<u8>>>,
    ) -> Result<Self, SqlitexError> {
        let mut snapshot_id = NEXT_SNAPSHOT_ID.load(Ordering::Relaxed);
        loop {
            if snapshot_id >= u64::MAX / 2 {
                return Err(SqlitexError::Driver("snapshot identity exhausted".into()));
            }
            match NEXT_SNAPSHOT_ID.compare_exchange_weak(
                snapshot_id,
                snapshot_id + 1,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => break,
                Err(current) => snapshot_id = current,
            }
        }
        let main_key = format!("noko-mem-snapshot-{snapshot_id}.db");
        let wal_key = format!("{main_key}-wal");
        Ok(Self {
            snapshot_id,
            main_key,
            wal_key,
            main_bytes: Arc::new(main_bytes),
            wal_bytes: wal_bytes.filter(|b| !b.is_empty()).map(Arc::new),
        })
    }

    pub fn open_isolated(self) -> Result<(Arc<Database>, Arc<Connection>), LimboError> {
        let main_key = self.main_key.clone();
        let io: Arc<dyn IO> = Arc::new(self);
        let options = OpenOptions::new(Arc::new(SqliteDialect))
            .flags(OpenFlags::ReadOnly | OpenFlags::NoLock)
            .db_opts(DatabaseOpts::new());
        let db = Database::do_open(io, &main_key, options)?;
        let conn = db.connect()?;
        {
            let mut probe = conn.prepare("SELECT count(*) FROM sqlite_schema")?;
            probe.run_with_row_callback(|_| Ok(()))?;
        }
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
    bytes: Arc<Zeroizing<Vec<u8>>>,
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
        c.complete(
            i32::try_from(to_copy)
                .map_err(|_| LimboError::InternalError("read size overflow".into()))?,
        );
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
                None => Err(::turso::core::io_error(
                    io::Error::from(io::ErrorKind::NotFound),
                    "open",
                )),
            }
        } else {
            Err(::turso::core::io_error(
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
                ino: self.snapshot_id * 2,
            })
        } else if path == self.wal_key && self.wal_bytes.is_some() {
            Ok(FileId {
                dev: u64::MAX,
                ino: (self.snapshot_id * 2) | 1,
            })
        } else {
            Err(::turso::core::io_error(
                io::Error::from(io::ErrorKind::NotFound),
                "file_id",
            ))
        }
    }
}

const CHUNK: usize = 64 * 1024;
type Identity = (u64, u64, u64);

/// Captured source bytes and the main file identity verified across both passes.
pub struct MemoryReadSnapshot {
    main: Zeroizing<Vec<u8>>,
    wal: Option<Zeroizing<Vec<u8>>>,
    source: FileId,
}

/// Outcome of a gated read admission for one database inode.
pub(crate) enum Captured {
    /// No live in-process database held the inode; bytes were captured.
    Snapshot(MemoryReadSnapshot),
    /// A live in-process database holds the inode; reads must go through it
    /// because capturing would open and close descriptors on a locked inode.
    Live(Arc<Database>),
}

impl MemoryReadSnapshot {
    /// Capture a stable main file and optional WAL without touching either file.
    ///
    /// The capture holds the inode's process-local open gate, so it never races a
    /// same-process writable open of that inode. When the inode is already open in
    /// this process through a live `Database`, capturing would open and close a
    /// descriptor on it and release its process-scoped `fcntl` lock, so this
    /// returns `SqlitexError::CantOpen`; use `noko_sqlitex::turso::Database::open`
    /// with a read-only mode, which serves such reads through the live handle.
    pub fn capture(
        path: &Path,
        opts: &SqliteOptions,
        cancel: &CancellationToken,
    ) -> Result<Self, SqlitexError> {
        match read_gated(path, opts, cancel)?.0 {
            Captured::Snapshot(snapshot) => Ok(snapshot),
            Captured::Live(_) => Err(SqlitexError::CantOpen(
                "database is open in this process; capture would release its locks".into(),
            )),
        }
    }

    fn capture_once_with(
        path: &Path,
        expected: Option<FileId>,
        cancel: &CancellationToken,
        after_first_pass: impl FnOnce(),
    ) -> Result<Self, SqlitexError> {
        let mut wal_name = path.as_os_str().to_os_string();
        wal_name.push("-wal");
        let wal_path = PathBuf::from(wal_name);
        let (main_id, main) = capture_file(path, expected, cancel)?;
        let wal = match capture_file(&wal_path, None, cancel) {
            Ok((id, bytes)) => {
                if !bytes.is_empty() && !has_valid_wal_header(&bytes) {
                    return Err(SqlitexError::CantOpen("corrupt WAL header".into()));
                }
                Some((id, bytes))
            }
            Err(SqlitexError::Io(error)) if error.kind() == io::ErrorKind::NotFound => None,
            Err(SqlitexError::Io(error)) => return Err(SqlitexError::CantOpen(error.to_string())),
            Err(error) => return Err(error),
        };
        after_first_pass();
        let mut scratch = [0_u8; CHUNK];
        if !verify_file(path, main_id, &main, &mut scratch, cancel)? {
            return Err(SqlitexError::Busy);
        }
        match &wal {
            Some((id, bytes)) if !verify_file(&wal_path, *id, bytes, &mut scratch, cancel)? => {
                return Err(SqlitexError::Busy);
            }
            None => match open_file(&wal_path) {
                Err(SqlitexError::Io(error)) if error.kind() == io::ErrorKind::NotFound => (),
                Ok(_) => return Err(SqlitexError::Busy),
                Err(error) => return Err(error),
            },
            _ => (),
        }
        Ok(Self {
            main,
            wal: wal.map(|(_, bytes)| bytes),
            source: FileId {
                dev: main_id.0,
                ino: main_id.1,
            },
        })
    }

    pub fn source_id(&self) -> FileId {
        self.source
    }

    pub fn open_readonly(self) -> Result<(Arc<Database>, Arc<Connection>), SqlitexError> {
        ReadOnlyMemorySnapshotIo::from_zeroizing(self.main, self.wal)?
            .open_isolated()
            .map_err(Into::into)
    }
}

/// Serves a read admission for the inode `guard` holds.
///
/// Must be called while holding the inode gate. A live in-process database is
/// returned without opening any descriptor; otherwise the fd-based capture runs
/// (retrying concurrent mutations up to `busy_timeout`), and the held gate keeps
/// a same-process writable open of the inode from acquiring locks before the
/// capture descriptors close. A path that no longer names the gated inode fails
/// with `SqlitexError::FileReplaced`.
pub(crate) fn capture_under(
    guard: &super::gate::InodeGuard,
    path: &Path,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
) -> Result<Captured, SqlitexError> {
    if let Some(live) = super::gate::live_database(guard.id()) {
        return Ok(Captured::Live(live));
    }
    let deadline = Instant::now().checked_add(opts.busy_timeout);
    let mut delay = Duration::from_millis(1);
    loop {
        match MemoryReadSnapshot::capture_once_with(path, Some(guard.id()), cancel, || {}) {
            Err(SqlitexError::Busy)
                if opts.wait_for_locks && deadline.is_some_and(|end| Instant::now() < end) =>
            {
                cancelled(cancel)?;
                let remaining = deadline.map_or(Duration::ZERO, |end| {
                    end.saturating_duration_since(Instant::now())
                });
                std::thread::sleep(delay.min(remaining));
                delay = (delay * 2).min(Duration::from_millis(25));
            }
            result => return result.map(Captured::Snapshot),
        }
    }
}

/// Gated read admission for a path: `lstat`, take the inode gate, then
/// [`capture_under`]. A path replaced between `lstat` and capture is retried
/// against its new inode up to `busy_timeout` (reported as `Busy` otherwise).
/// The returned guard is still held so the caller can finish using a live
/// handle under the gate.
pub(crate) fn read_gated(
    path: &Path,
    opts: &SqliteOptions,
    cancel: &CancellationToken,
) -> Result<(Captured, super::gate::InodeGuard), SqlitexError> {
    let deadline = Instant::now().checked_add(opts.busy_timeout);
    loop {
        cancelled(cancel)?;
        let Some(id) = super::gate::path_identity(path)? else {
            return Err(SqlitexError::Io(io::Error::from(io::ErrorKind::NotFound)));
        };
        let guard = super::gate::lock_inode(id);
        match capture_under(&guard, path, opts, cancel) {
            Ok(captured) => return Ok((captured, guard)),
            Err(SqlitexError::FileReplaced(_)) => {
                drop(guard);
                if !(opts.wait_for_locks && deadline.is_some_and(|end| Instant::now() < end)) {
                    return Err(SqlitexError::Busy);
                }
                std::thread::sleep(Duration::from_millis(1));
            }
            Err(error) => return Err(error),
        }
    }
}

fn cancelled(cancel: &CancellationToken) -> Result<(), SqlitexError> {
    if cancel.is_cancelled() {
        Err(SqlitexError::Cancelled)
    } else {
        Ok(())
    }
}

fn open_file(path: &Path) -> Result<std::fs::File, SqlitexError> {
    shared_wal::open_nofollow(path, false, false).map_err(|error| {
        if shared_wal::is_symlink_error(&error) {
            SqlitexError::SymlinkRejected(path.to_owned())
        } else {
            SqlitexError::Io(error)
        }
    })
}

fn capture_file(
    path: &Path,
    expected: Option<FileId>,
    cancel: &CancellationToken,
) -> Result<(Identity, Zeroizing<Vec<u8>>), SqlitexError> {
    cancelled(cancel)?;
    let mut file = open_file(path)?;
    let meta = file.metadata()?;
    if expected.is_some_and(|id| (id.dev, id.ino) != (meta.dev(), meta.ino())) {
        // The path no longer names the gated inode; the inode we opened may be
        // live in this process, so never release it with a plain close.
        super::gate::dispose_unexpected_fd(file);
        return Err(SqlitexError::FileReplaced(path.to_owned()));
    }
    let size = usize::try_from(meta.len()).map_err(|_| {
        io::Error::new(
            io::ErrorKind::OutOfMemory,
            "snapshot length exceeds address space",
        )
    })?;
    let mut bytes = reserve_snapshot(size)?;
    let mut scratch = [0_u8; CHUNK];
    loop {
        cancelled(cancel)?;
        let count = file.read(&mut scratch)?;
        if count == 0 {
            break;
        }
        if count > size.saturating_sub(bytes.len()) {
            return Err(SqlitexError::Busy);
        }
        bytes.extend_from_slice(&scratch[..count]);
    }
    if bytes.len() != size {
        return Err(SqlitexError::Busy);
    }
    Ok(((meta.dev(), meta.ino(), meta.len()), bytes))
}

fn reserve_snapshot(size: usize) -> Result<Zeroizing<Vec<u8>>, SqlitexError> {
    let mut bytes = Zeroizing::new(Vec::new());
    bytes
        .try_reserve_exact(size)
        .map_err(|_| io::Error::new(io::ErrorKind::OutOfMemory, "snapshot allocation refused"))?;
    Ok(bytes)
}

fn verify_file(
    path: &Path,
    id: Identity,
    bytes: &[u8],
    scratch: &mut [u8],
    cancel: &CancellationToken,
) -> Result<bool, SqlitexError> {
    cancelled(cancel)?;
    let mut file = match open_file(path) {
        Err(SqlitexError::Io(error)) if error.kind() == io::ErrorKind::NotFound => {
            return Ok(false);
        }
        other => other?,
    };
    let meta = file.metadata()?;
    if (meta.dev(), meta.ino()) != (id.0, id.1) {
        super::gate::dispose_unexpected_fd(file);
        return Ok(false);
    }
    if meta.len() != id.2 {
        return Ok(false);
    }
    let mut offset = 0usize;
    loop {
        cancelled(cancel)?;
        let count = file.read(scratch)?;
        if count == 0 {
            break;
        }
        let end = offset.saturating_add(count);
        if end > bytes.len() || scratch[..count] != bytes[offset..end] {
            return Ok(false);
        }
        offset = end;
    }
    Ok(offset == bytes.len())
}

#[cfg(test)]
mod tests {
    use super::reserve_snapshot;
    use crate::turso::SqlitexError;

    #[test]
    fn capture_rejects_mutated_main_and_new_wal_between_passes() {
        use super::MemoryReadSnapshot;
        use tokio_util::sync::CancellationToken;

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("db");
        std::fs::write(&path, b"original").unwrap();
        let token = CancellationToken::new();
        let result = MemoryReadSnapshot::capture_once_with(&path, None, &token, || {
            std::fs::write(&path, b"modified").unwrap();
        });
        assert!(matches!(result, Err(SqlitexError::Busy)));
        let result = MemoryReadSnapshot::capture_once_with(&path, None, &token, || {
            std::fs::write(dir.path().join("db-wal"), []).unwrap();
        });
        assert!(matches!(result, Err(SqlitexError::Busy)));
        let wal = dir.path().join("db-wal");
        let mut bytes = vec![0_u8; 64 * 1024 + 64];
        bytes[..4].copy_from_slice(&[0x37, 0x7f, 0x06, 0x82]);
        std::fs::write(&wal, &bytes).unwrap();
        let result = MemoryReadSnapshot::capture_once_with(&path, None, &token, || {
            bytes[64 * 1024 + 1] = 1;
            std::fs::write(&wal, &bytes).unwrap();
        });
        assert!(matches!(result, Err(SqlitexError::Busy)));
    }

    #[test]
    fn impossible_snapshot_allocation_returns_out_of_memory() {
        assert!(
            matches!(reserve_snapshot(usize::MAX), Err(SqlitexError::Io(error)) if error.kind() == std::io::ErrorKind::OutOfMemory)
        );
    }
}
