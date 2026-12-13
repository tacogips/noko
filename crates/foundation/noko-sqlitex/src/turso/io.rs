//! File IO with kernel-enforced no-follow opens and shared WAL coordination.
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::ptr::NonNull;
use std::sync::{Arc, Mutex};

use ::turso::core::io::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion};
use ::turso::core::{
    Buffer, Clock, Completion, File as TursoFile, IO, LimboError, MonotonicInstant, OpenFlags,
    WallClockInstant,
};
use noko_fsafe::shared_wal::{self, SharedMapping};

type Result<T> = std::result::Result<T, LimboError>;

fn io_error(error: io::Error, operation: &'static str) -> LimboError {
    ::turso::core::io_error(error, operation)
}

/// Host IO that opens database files without following their final symlink.
pub struct NoFollowIo {
    main_os: PathBuf,
    logical_main: String,
    nofollow: bool,
    main_must_exist: bool,
    expected_main_id: Option<FileId>,
    read_only: bool,
    failure: Mutex<Option<super::SqlitexError>>,
    opened_main_id: Mutex<Option<FileId>>,
}

impl NoFollowIo {
    /// Configures an IO instance for a particular database path.
    pub fn new(
        main_path: String,
        nofollow: bool,
        main_must_exist: bool,
        expected_main_id: Option<FileId>,
    ) -> Self {
        Self {
            main_os: PathBuf::from(&main_path),
            logical_main: main_path,
            nofollow,
            main_must_exist,
            expected_main_id,
            read_only: false,
            failure: Mutex::new(None),
            opened_main_id: Mutex::new(None),
        }
    }

    /// Configures a lossless native path and an injective UTF-8 driver identity.
    pub fn from_native_path(
        main_path: PathBuf,
        nofollow: bool,
        main_must_exist: bool,
        expected_main_id: Option<FileId>,
    ) -> Self {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let bytes = main_path.as_os_str().as_bytes();
        let mut encoded = String::with_capacity(bytes.len().saturating_mul(2));
        for byte in bytes {
            encoded.push(char::from(HEX[usize::from(byte >> 4)]));
            encoded.push(char::from(HEX[usize::from(byte & 0x0f)]));
        }
        let name = format!(".noko-native-{encoded}");
        let logical_main = main_path
            .to_str()
            .filter(|path| {
                !path.is_empty()
                    && !path.starts_with(":memory:")
                    && !path.starts_with("file::memory:")
            })
            .map(str::to_owned)
            .unwrap_or_else(|| {
                main_path
                    .parent()
                    .and_then(Path::to_str)
                    .filter(|parent| !parent.is_empty())
                    .map(|parent| format!("{}/{name}", parent.trim_end_matches('/')))
                    .unwrap_or(name)
            });
        Self {
            main_os: main_path,
            logical_main,
            nofollow,
            main_must_exist,
            expected_main_id,
            read_only: false,
            failure: Mutex::new(None),
            opened_main_id: Mutex::new(None),
        }
    }

    /// Returns the UTF-8 identity to pass to Turso for this native path.
    pub fn logical_main(&self) -> &str {
        &self.logical_main
    }

    fn resolve_native_path(&self, requested: &str) -> PathBuf {
        if requested == self.logical_main {
            return self.main_os.clone();
        }
        if let Some(suffix) = requested.strip_prefix(&self.logical_main)
            && matches!(suffix, "-wal" | "-tshm" | "-wal-tshm" | "-journal")
        {
            return append_os_suffix(&self.main_os, suffix);
        }
        PathBuf::from(requested)
    }

    /// Restricts all files, including WAL sidecars, to read-only opens.
    pub fn with_read_only(mut self) -> Self {
        self.read_only = true;
        self
    }

    /// Takes a no-follow or identity failure recorded during a database open.
    pub fn take_open_failure(&self) -> Option<super::SqlitexError> {
        self.failure
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take()
    }

    /// Returns the kernel identity (`fstat`) of the main database file this IO
    /// opened, or `None` when Turso never opened it (for example a registry hit).
    pub fn opened_main_id(&self) -> Option<FileId> {
        *self
            .opened_main_id
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn main_id_conflicts(&self, id: FileId) -> bool {
        self.expected_main_id.is_some_and(|expected| expected != id)
            || self.opened_main_id().is_some_and(|previous| previous != id)
    }

    fn record_failure(&self, error: super::SqlitexError) {
        *self
            .failure
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(error);
    }
}

/// Permission bits for database files and sidecars created by this IO.
const CREATED_FILE_MODE: u32 = 0o600;

/// Opens `path` without following a final symlink, creating it owner-only
/// (`0600`) when `create` is set, and rejects anything but a regular file.
///
/// `O_NOFOLLOW` makes the kernel refuse a symlinked leaf (`ELOOP`) whether or
/// not `O_CREAT` is set, so creation never happens through a symlink.
fn open_nofollow_private(path: &Path, write: bool, create: bool) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(write)
        .create(create)
        .mode(CREATED_FILE_MODE)
        // NONBLOCK prevents a malicious FIFO from blocking before the fstat check.
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "not a regular file",
        ));
    }
    Ok(file)
}

fn append_os_suffix(base: &Path, suffix: &str) -> PathBuf {
    let mut path = base.as_os_str().to_os_string();
    path.push(suffix);
    PathBuf::from(path)
}

impl Clock for NoFollowIo {
    fn current_time_monotonic(&self) -> MonotonicInstant {
        MonotonicInstant::now()
    }
    fn current_time_wall_clock(&self) -> WallClockInstant {
        WallClockInstant::now()
    }
}

impl IO for NoFollowIo {
    fn open_file(&self, path: &str, flags: OpenFlags, _direct: bool) -> Result<Arc<dyn TursoFile>> {
        let native_path = self.resolve_native_path(path);
        let write = !self.read_only && !flags.contains(OpenFlags::ReadOnly);
        // The main file keeps "must exist" semantics whenever the open requires an
        // existing database (or a gated identity); sidecars (`-wal`, `-tshm`, ...)
        // stay creatable so a fully checkpointed database without sidecars opens.
        let create = write
            && flags.contains(OpenFlags::Create)
            && !(path == self.logical_main
                && (self.main_must_exist || self.expected_main_id.is_some()));
        let file = if self.nofollow {
            open_nofollow_private(&native_path, write, create).map_err(|error| {
                if shared_wal::is_symlink_error(&error) {
                    self.record_failure(super::SqlitexError::SymlinkRejected(native_path.clone()));
                }
                io_error(error, "open")
            })?
        } else {
            let file = OpenOptions::new()
                .read(true)
                .write(write)
                .create(create)
                .mode(CREATED_FILE_MODE)
                .open(&native_path)
                .map_err(|error| io_error(error, "open"))?;
            if !file
                .metadata()
                .map_err(|error| io_error(error, "metadata"))?
                .is_file()
            {
                return Err(io_error(
                    io::Error::new(io::ErrorKind::InvalidInput, "not a regular file"),
                    "open",
                ));
            }
            file
        };
        if path == self.logical_main {
            let metadata = file
                .metadata()
                .map_err(|error| io_error(error, "metadata"))?;
            let actual = FileId {
                dev: metadata.dev(),
                ino: metadata.ino(),
            };
            if self.main_id_conflicts(actual) {
                self.record_failure(super::SqlitexError::FileReplaced(native_path));
                // The unexpected inode may be live in this process; never let a plain
                // close release its process-scoped fcntl lock.
                super::gate::dispose_unexpected_fd(file);
                return Err(LimboError::InternalError(
                    "database file replaced during open".into(),
                ));
            }
            *self
                .opened_main_id
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(actual);
        }
        let file = Arc::new(HostFile(file));
        if write && !flags.contains(OpenFlags::NoLock) {
            file.lock_file(true)?;
        }
        Ok(file)
    }

    fn open_shared_wal_file(&self, path: &str) -> Result<Arc<dyn TursoFile>> {
        if self.read_only {
            return Err(LimboError::ReadOnly);
        }
        self.open_file(path, OpenFlags::Create | OpenFlags::NoLock, false)
    }
    fn remove_file(&self, path: &str) -> Result<()> {
        if self.read_only {
            return Err(LimboError::ReadOnly);
        }
        fs::remove_file(self.resolve_native_path(path)).map_err(|error| io_error(error, "remove"))
    }
    fn supports_shared_wal_coordination(&self) -> bool {
        !self.read_only
    }
    fn file_id(&self, path: &str) -> Result<FileId> {
        let native_path = self.resolve_native_path(path);
        let metadata =
            fs::symlink_metadata(&native_path).map_err(|error| io_error(error, "file_id"))?;
        if metadata.file_type().is_symlink() {
            self.record_failure(super::SqlitexError::SymlinkRejected(native_path));
            return Err(LimboError::InternalError("symlink rejected".into()));
        }
        let id = FileId {
            dev: metadata.dev(),
            ino: metadata.ino(),
        };
        if path == self.logical_main && self.main_id_conflicts(id) {
            self.record_failure(super::SqlitexError::FileReplaced(native_path));
            return Err(LimboError::InternalError(
                "database file replaced during open".into(),
            ));
        }
        Ok(id)
    }
}

struct HostFile(File);
struct Mapping(SharedMapping);
impl SharedWalMappedRegion for Mapping {
    fn ptr(&self) -> NonNull<u8> {
        self.0.ptr()
    }
    fn len(&self) -> usize {
        self.0.len()
    }
}

fn ofd(kind: SharedWalLockKind) -> bool {
    matches!(kind, SharedWalLockKind::LinuxOfd)
}

impl TursoFile for HostFile {
    fn lock_file(&self, exclusive: bool) -> Result<()> {
        shared_wal::file_lock(&self.0, exclusive)
            .map_err(|error| LimboError::LockingError(error.to_string()))
    }
    fn unlock_file(&self) -> Result<()> {
        shared_wal::file_unlock(&self.0).map_err(|error| io_error(error, "unlock"))
    }
    fn pread(&self, pos: u64, c: Completion) -> Result<Completion> {
        let buf = c.as_read().buf().as_mut_slice();
        let size = loop {
            match self.0.read_at(buf, pos) {
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                result => break result.map_err(|error| io_error(error, "pread"))?,
            }
        };
        let size = i32::try_from(size)
            .map_err(|_| LimboError::InternalError("read size overflow".into()))?;
        c.complete(size);
        Ok(c)
    }
    fn pwrite(&self, pos: u64, buffer: Arc<Buffer>, c: Completion) -> Result<Completion> {
        let buf = buffer.as_slice();
        let mut written = 0usize;
        while written < buf.len() {
            let offset = pos
                .checked_add(written as u64)
                .ok_or_else(|| LimboError::InternalError("write offset overflow".into()))?;
            match self.0.write_at(&buf[written..], offset) {
                Ok(0) => {
                    return Err(io_error(
                        io::Error::from(io::ErrorKind::WriteZero),
                        "pwrite",
                    ));
                }
                Ok(n) => written += n,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(io_error(error, "pwrite")),
            }
        }
        let written = i32::try_from(written)
            .map_err(|_| LimboError::InternalError("write size overflow".into()))?;
        c.complete(written);
        Ok(c)
    }
    fn sync(&self, c: Completion, sync_type: FileSyncType) -> Result<Completion> {
        match sync_type {
            FileSyncType::Fsync => self.0.sync_all(),
            FileSyncType::FullFsync => shared_wal::full_fsync(&self.0),
        }
        .map_err(|error| io_error(error, "sync"))?;
        c.complete(0);
        Ok(c)
    }
    fn size(&self) -> Result<u64> {
        Ok(self
            .0
            .metadata()
            .map_err(|error| io_error(error, "metadata"))?
            .len())
    }
    fn truncate(&self, len: u64, c: Completion) -> Result<Completion> {
        self.0
            .set_len(len)
            .map_err(|error| io_error(error, "truncate"))?;
        c.complete(0);
        Ok(c)
    }
    fn shared_wal_lock_byte(
        &self,
        offset: u64,
        exclusive: bool,
        kind: SharedWalLockKind,
    ) -> Result<()> {
        shared_wal::byte_lock(self.0.as_fd(), offset, exclusive, true, ofd(kind))
            .map(|_| ())
            .map_err(|error| io_error(error, "wal lock"))
    }
    fn shared_wal_try_lock_byte(
        &self,
        offset: u64,
        exclusive: bool,
        kind: SharedWalLockKind,
    ) -> Result<bool> {
        shared_wal::byte_lock(self.0.as_fd(), offset, exclusive, false, ofd(kind))
            .map_err(|error| io_error(error, "wal lock"))
    }
    fn shared_wal_unlock_byte(&self, offset: u64, kind: SharedWalLockKind) -> Result<()> {
        shared_wal::byte_unlock(self.0.as_fd(), offset, ofd(kind))
            .map_err(|error| io_error(error, "wal unlock"))
    }
    fn shared_wal_set_len(&self, len: u64) -> Result<()> {
        self.0
            .set_len(len)
            .map_err(|error| io_error(error, "wal resize"))
    }
    fn shared_wal_map(&self, offset: u64, len: usize) -> Result<Box<dyn SharedWalMappedRegion>> {
        SharedMapping::map(self.0.as_fd(), offset, len)
            .map(|mapping| Box::new(Mapping(mapping)) as Box<dyn SharedWalMappedRegion>)
            .map_err(|error| io_error(error, "wal map"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_os = "linux")]
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::fs::symlink;

    #[test]
    #[cfg(target_os = "linux")]
    fn native_paths_preserve_non_utf8_main_and_sidecars() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir
            .path()
            .join(std::ffi::OsString::from_vec(b"db-\xff".to_vec()));
        let io = NoFollowIo::from_native_path(main.clone(), true, false, None);
        let logical = io.logical_main();
        io.open_file(logical, OpenFlags::Create | OpenFlags::NoLock, false)
            .unwrap();
        assert_eq!(
            io.file_id(logical).unwrap().ino,
            fs::metadata(&main).unwrap().ino()
        );
        let wal = format!("{logical}-wal");
        io.open_file(&wal, OpenFlags::Create | OpenFlags::NoLock, false)
            .unwrap();
        assert!(append_os_suffix(&main, "-wal").exists());
        io.remove_file(&wal).unwrap();
        assert!(!append_os_suffix(&main, "-wal").exists());
    }

    #[test]
    fn native_paths_open_main_and_sidecar_using_real_paths() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("native.db");
        let io = NoFollowIo::from_native_path(main.clone(), true, false, None);
        let logical = io.logical_main();
        io.open_file(logical, OpenFlags::Create | OpenFlags::NoLock, false)
            .unwrap();
        assert_eq!(
            io.file_id(logical).unwrap().ino,
            fs::metadata(&main).unwrap().ino()
        );
        let wal = format!("{logical}-wal");
        io.open_file(&wal, OpenFlags::Create | OpenFlags::NoLock, false)
            .unwrap();
        assert!(append_os_suffix(&main, "-wal").exists());
        io.remove_file(&wal).unwrap();
        assert!(!append_os_suffix(&main, "-wal").exists());
    }

    #[test]
    fn rejects_symlinks_and_replacement_and_does_not_create_existing_main() {
        let dir = tempfile::tempdir().unwrap();
        let original = dir.path().join("original");
        let replacement = dir.path().join("replacement");
        let link = dir.path().join("link");
        fs::write(&original, b"original").unwrap();
        fs::write(&replacement, b"replacement").unwrap();
        symlink(&replacement, &link).unwrap();
        let link_path = link.to_str().unwrap().to_owned();
        let nofollow = NoFollowIo::new(link_path.clone(), true, false, None);
        assert!(
            nofollow
                .open_file(&link_path, OpenFlags::Create, false)
                .is_err()
        );
        assert!(
            matches!(nofollow.take_open_failure(), Some(super::super::SqlitexError::SymlinkRejected(path)) if path == link)
        );
        assert!(nofollow.take_open_failure().is_none());
        assert_eq!(fs::read(&replacement).unwrap(), b"replacement");
        let original_meta = fs::metadata(&original).unwrap();
        let id = FileId {
            dev: original_meta.dev(),
            ino: original_meta.ino(),
        };
        let path = replacement.to_str().unwrap().to_owned();
        let bound = NoFollowIo::new(path.clone(), true, true, Some(id));
        assert!(bound.open_file(&path, OpenFlags::Create, false).is_err());
        assert!(
            matches!(bound.take_open_failure(), Some(super::super::SqlitexError::FileReplaced(path)) if path == replacement)
        );
        assert_eq!(fs::read(&replacement).unwrap(), b"replacement");
        let missing = dir.path().join("missing");
        let path = missing.to_str().unwrap().to_owned();
        let existing = NoFollowIo::new(path.clone(), true, true, None);
        assert!(existing.open_file(&path, OpenFlags::Create, false).is_err());
        assert!(!missing.exists());
        let preflight_bound = NoFollowIo::new(path.clone(), true, false, Some(id));
        assert!(
            preflight_bound
                .open_file(&path, OpenFlags::Create, false)
                .is_err()
        );
        assert!(!missing.exists());
    }

    #[test]
    fn rejects_wal_and_shared_memory_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("main.db");
        let victim = dir.path().join("victim");
        fs::write(&victim, b"keep").unwrap();
        let main_path = main.to_str().unwrap().to_owned();
        let nofollow = NoFollowIo::new(main_path.clone(), true, false, None);
        for suffix in ["-wal", "-tshm"] {
            let sidecar = format!("{main_path}{suffix}");
            symlink(&victim, &sidecar).unwrap();
            assert!(
                nofollow
                    .open_file(&sidecar, OpenFlags::Create | OpenFlags::NoLock, false)
                    .is_err()
            );
            assert!(nofollow.open_shared_wal_file(&sidecar).is_err());
            assert!(
                matches!(nofollow.take_open_failure(), Some(super::super::SqlitexError::SymlinkRejected(path)) if path == std::path::Path::new(&sidecar))
            );
            assert_eq!(fs::read(&victim).unwrap(), b"keep");
        }
    }

    #[test]
    fn read_only_never_creates_sidecars_even_when_requested() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("main.db");
        fs::write(&main, b"main").unwrap();
        let main_path = main.to_str().unwrap().to_owned();
        let nofollow = NoFollowIo::new(main_path.clone(), true, true, None).with_read_only();
        let sidecar = format!("{main_path}-tshm");
        assert!(nofollow.open_shared_wal_file(&sidecar).is_err());
        assert!(!std::path::Path::new(&sidecar).exists());
        assert!(nofollow.remove_file(&main_path).is_err());
        assert_eq!(fs::read(main).unwrap(), b"main");
    }

    #[test]
    fn core_can_read_and_write_using_nofollow_io() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("main.db");
        let path = main.to_str().unwrap();
        let io = Arc::new(NoFollowIo::new(path.into(), true, false, None));
        let options = ::turso::core::DatabaseOpts::new().with_multiprocess_wal(true);
        let db = ::turso::core::Database::open_file_with_flags(
            io,
            path,
            OpenFlags::Create,
            options,
            None,
            Arc::new(::turso::core::SqliteDialect),
        )
        .unwrap();
        let connection = db.connect().unwrap();
        connection.execute("CREATE TABLE t (v INTEGER)").unwrap();
        connection.execute("INSERT INTO t VALUES (42)").unwrap();
        let mut stmt = connection.query("SELECT v FROM t").unwrap().unwrap();
        let rows = stmt.run_collect_rows().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(
            super::super::SqlValue::from(rows[0][0].as_ref()),
            super::super::SqlValue::Int(42)
        );
        drop(stmt);
        drop(connection);
        drop(db);
        let mut before: Vec<_> = fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| {
                let path = entry.unwrap().path();
                (path.clone(), fs::read(path).unwrap())
            })
            .collect();
        let readonly = Arc::new(NoFollowIo::new(path.into(), true, true, None).with_read_only());
        let db = ::turso::core::Database::open_file_with_flags(
            readonly,
            path,
            OpenFlags::ReadOnly,
            ::turso::core::DatabaseOpts::new(),
            None,
            Arc::new(::turso::core::SqliteDialect),
        )
        .unwrap();
        let connection = db.connect().unwrap();
        let mut stmt = connection.query("SELECT v FROM t").unwrap().unwrap();
        let rows = stmt.run_collect_rows().unwrap();
        assert_eq!(
            super::super::SqlValue::from(rows[0][0].as_ref()),
            super::super::SqlValue::Int(42)
        );
        drop(stmt);
        drop(connection);
        drop(db);
        let mut after: Vec<_> = fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| {
                let path = entry.unwrap().path();
                (path.clone(), fs::read(path).unwrap())
            })
            .collect();
        before.sort();
        after.sort();
        assert_eq!(before, after);
    }
}
