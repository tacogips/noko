//! Descriptor-bound safe-Rust Turso IO for admitted cache databases.
//!
//! Admission must reserve the main inode before opening it and must validate and
//! durably create the descriptors before constructing a [`BoundIo`]. The IO only
//! serves those pre-opened descriptors, keeps engine scratch files in memory, and
//! fails closed on every other path.
#![forbid(unsafe_code)]
use super::CacheError;
use nix::{
    fcntl::{FcntlArg, fcntl},
    libc,
};
use noko_sqlitex::turso::core::{
    Buffer, Clock, Completion, File as TursoFile, FileId, FileSyncType, IO, LimboError, MemoryIO,
    MonotonicInstant, OpenFlags, WallClockInstant,
};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use std::{
    collections::HashMap,
    fs::File,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::fs::FileExt,
    },
    path::PathBuf,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
type FileIdentity = (u64, u64);

// rustix uses platform-specific device and inode types.
#[allow(clippy::unnecessary_cast)]
fn file_identity(stat: &fs::Stat) -> FileIdentity {
    (stat.st_dev as u64, stat.st_ino as u64)
}

#[derive(Default)]
struct Reservations {
    by_inode: HashMap<FileIdentity, Vec<OwnedFd>>,
    unidentified: Vec<OwnedFd>,
}

static RESERVED: OnceLock<Mutex<Reservations>> = OnceLock::new();
#[cfg(test)]
thread_local! {
    static BEFORE_CHECKED_OPEN: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        std::cell::RefCell::new(None);
}

/// Process-wide reservation must precede every open of the admitted main inode.
pub(super) struct Reservation((u64, u64));
impl Reservation {
    pub(super) fn identity(&self) -> (u64, u64) {
        self.0
    }

    pub(super) fn acquire(dir: &OwnedFd, name: &str) -> Result<Self, CacheError> {
        let mut reserved = RESERVED
            .get_or_init(Mutex::default)
            .lock()
            .map_err(|_| CacheError::Busy)?;
        let stat = fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|e| CacheError::Io(e.into()))?;
        if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile || stat.st_nlink != 1 {
            return Err(CacheError::ForeignDatabase);
        }
        let identity = file_identity(&stat);
        if reserved.by_inode.contains_key(&identity) {
            return Err(CacheError::Busy);
        }
        reserved.by_inode.insert(identity, Vec::new());
        Ok(Self(identity))
    }
}
/// Open a named entry without closing an alias of another active cache inode.
/// The bound IO never opens paths itself, so every descriptor passes through here.
pub(super) fn checked_open(
    dir: &OwnedFd,
    name: &str,
    flags: OFlags,
    mode: Mode,
    owner: Option<(u64, u64)>,
) -> Result<OwnedFd, CacheError> {
    let mut reserved = RESERVED
        .get_or_init(Mutex::default)
        .lock()
        .map_err(|_| CacheError::Busy)?;
    let before = match fs::statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) => {
            if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
                return Err(CacheError::ForeignDatabase);
            }
            Some(file_identity(&stat))
        }
        Err(rustix::io::Errno::NOENT) => None,
        Err(e) => return Err(CacheError::Io(e.into())),
    };
    if before.is_some_and(|id| reserved.by_inode.contains_key(&id) && owner != Some(id)) {
        return Err(CacheError::Busy);
    }
    #[cfg(test)]
    BEFORE_CHECKED_OPEN.with(|hook| {
        if let Some(callback) = hook.borrow_mut().take() {
            callback();
        }
    });
    let fd = fs::openat(dir, name, flags | OFlags::NONBLOCK, mode)
        .map_err(|e| CacheError::Io(e.into()))?;
    let stat = match fs::fstat(&fd) {
        Ok(stat) => stat,
        Err(e) => {
            // An unidentified descriptor may alias any held lock. Retain it
            // until every current reservation closes.
            if !reserved.by_inode.is_empty() {
                reserved.unidentified.push(fd);
            }
            return Err(CacheError::Io(e.into()));
        }
    };
    let opened = file_identity(&stat);
    if owner != Some(opened)
        && let Some(quarantine) = reserved.by_inode.get_mut(&opened)
    {
        quarantine.push(fd);
        return Err(CacheError::Busy);
    }
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
        || before.is_some_and(|id| id != opened)
    {
        return Err(CacheError::ForeignDatabase);
    }
    Ok(fd)
}
impl Drop for Reservation {
    fn drop(&mut self) {
        if let Ok(mut reserved) = RESERVED.get_or_init(Mutex::default).lock() {
            reserved.by_inode.remove(&self.0);
            if reserved.by_inode.is_empty() {
                reserved.unidentified.clear();
            }
        }
    }
}

/// One descriptor bound by admission.
struct BoundFile {
    file: File,
    name: String,
    identity: FileIdentity,
}

/// The validated root and descriptors served by one [`BoundIo`].
struct Scope {
    root: PathBuf,
    dir: OwnedFd,
    root_identity: FileIdentity,
    files: [BoundFile; 2], // main, WAL
}

fn changed() -> LimboError {
    LimboError::InternalError("bound cache descriptor changed".into())
}

fn io_failure(operation: &str, error: std::io::Error) -> LimboError {
    LimboError::InternalError(format!("bound cache {operation} failed: {error}"))
}

impl Scope {
    /// Revalidate the owner root and the named entry against the held descriptor.
    fn verify(&self, index: usize) -> Result<(), LimboError> {
        let root = fs::statat(rustix::fs::CWD, &self.root, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|_| changed())?;
        let held = fs::fstat(&self.dir).map_err(|_| changed())?;
        let euid = rustix::process::geteuid().as_raw();
        if FileType::from_raw_mode(root.st_mode) != FileType::Directory
            || file_identity(&root) != self.root_identity
            || file_identity(&held) != self.root_identity
            || root.st_uid != euid
            || root.st_mode & 0o777 != 0o700
        {
            return Err(changed());
        }
        let bound = &self.files[index];
        let entry = fs::statat(&self.dir, bound.name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|_| changed())?;
        let fd = fs::fstat(&bound.file).map_err(|_| changed())?;
        if FileType::from_raw_mode(entry.st_mode) != FileType::RegularFile
            || file_identity(&entry) != bound.identity
            || file_identity(&fd) != bound.identity
            || entry.st_nlink != 1
            || entry.st_uid != euid
            || (index != 0 && entry.st_mode & 0o777 != 0o600)
        {
            return Err(changed());
        }
        Ok(())
    }
}

/// Turso IO serving only admission-validated cache descriptors.
///
/// The main path maps to the pre-opened main descriptor and `<main>-wal` to the
/// pre-opened `0600` WAL descriptor. Engine scratch files (`etilqs_*` vacuum
/// targets and `tursodb_temp_file` spill files) stay in RAM; any other path fails
/// closed. The IO never opens or closes a descriptor on the cache inodes, so the
/// process-scoped `fcntl` lock taken by admission is never released early.
pub(super) struct BoundIo {
    scope: Arc<Scope>,
    logical: String,
    wal: String,
    memory: Arc<MemoryIO>,
    main_opened: AtomicBool,
}

impl BoundIo {
    /// Bind validated main and WAL descriptors. The main identity must match the
    /// reservation taken before the main inode was first opened.
    pub(super) fn new(
        root: PathBuf,
        dir: OwnedFd,
        main: (String, File),
        wal: (String, File),
        reservation: &Reservation,
    ) -> Result<Arc<Self>, CacheError> {
        let root_stat = fs::fstat(&dir).map_err(|e| CacheError::Io(e.into()))?;
        let bind = |(name, file): (String, File)| -> Result<BoundFile, CacheError> {
            let identity = file_identity(&fs::fstat(&file).map_err(|e| CacheError::Io(e.into()))?);
            Ok(BoundFile {
                file,
                name,
                identity,
            })
        };
        let files = [bind(main)?, bind(wal)?];
        if files[0].identity != reservation.0 {
            return Err(CacheError::ForeignDatabase);
        }
        let leaf = files[0].name.clone();
        let scope = Arc::new(Scope {
            root,
            dir,
            root_identity: file_identity(&root_stat),
            files,
        });
        for index in 0..2 {
            scope
                .verify(index)
                .map_err(|_| CacheError::ForeignDatabase)?;
        }
        let logical = format!(
            "/noko-bound-cache/{}/{leaf}",
            NEXT_ID.fetch_add(1, Ordering::Relaxed)
        );
        Ok(Arc::new(Self {
            wal: format!("{logical}-wal"),
            logical,
            scope,
            memory: Arc::new(MemoryIO::new()),
            main_opened: AtomicBool::new(false),
        }))
    }

    /// The engine-facing path of the bound main database.
    pub(super) fn logical_path(&self) -> &str {
        &self.logical
    }

    /// Whether the engine opened the main database through this IO (a registry
    /// hit would instead reuse another instance's descriptors).
    pub(super) fn main_opened(&self) -> bool {
        self.main_opened.load(Ordering::SeqCst)
    }

    /// Current byte length of the bound WAL after revalidating it.
    pub(super) fn wal_len(&self) -> Result<u64, CacheError> {
        self.scope
            .verify(1)
            .map_err(|_| CacheError::ForeignDatabase)?;
        Ok(self.scope.files[1].file.metadata()?.len())
    }

    fn is_scratch(path: &str) -> bool {
        path.contains("etilqs_") || path.contains("tursodb_temp_file")
    }

    fn index(&self, path: &str) -> Option<usize> {
        if path == self.logical {
            Some(0)
        } else if path == self.wal {
            Some(1)
        } else {
            None
        }
    }
}

impl Clock for BoundIo {
    fn current_time_monotonic(&self) -> MonotonicInstant {
        MonotonicInstant::now()
    }
    fn current_time_wall_clock(&self) -> WallClockInstant {
        WallClockInstant::now()
    }
}

impl IO for BoundIo {
    fn open_file(
        &self,
        path: &str,
        flags: OpenFlags,
        direct: bool,
    ) -> Result<Arc<dyn TursoFile>, LimboError> {
        if Self::is_scratch(path) {
            return self.memory.open_file(path, flags, direct);
        }
        let index = self
            .index(path)
            .ok_or_else(|| LimboError::InternalError("unbound cache path".into()))?;
        if flags.contains(OpenFlags::ReadOnly) {
            return Err(LimboError::InternalError(
                "bound cache files are writable".into(),
            ));
        }
        self.scope.verify(index)?;
        if index == 0 {
            self.main_opened.store(true, Ordering::SeqCst);
        }
        Ok(Arc::new(BoundHandle {
            scope: Arc::clone(&self.scope),
            index,
        }))
    }

    fn remove_file(&self, path: &str) -> Result<(), LimboError> {
        if Self::is_scratch(path) {
            return self.memory.remove_file(path);
        }
        // The WAL entry stays pinned; emptying it is equivalent to removal.
        if self.index(path) != Some(1) {
            return Err(LimboError::InternalError(
                "refusing to remove a bound cache file".into(),
            ));
        }
        self.scope.verify(1)?;
        let file = &self.scope.files[1].file;
        file.set_len(0)
            .and_then(|()| file.sync_all())
            .map_err(|e| io_failure("WAL reset", e))
    }

    fn file_id(&self, path: &str) -> Result<FileId, LimboError> {
        let index = self
            .index(path)
            .ok_or_else(|| LimboError::InternalError("unbound cache path".into()))?;
        self.scope.verify(index)?;
        let (dev, ino) = self.scope.files[index].identity;
        Ok(FileId { dev, ino })
    }

    fn get_memory_io(&self) -> Arc<MemoryIO> {
        Arc::clone(&self.memory)
    }
}

struct BoundHandle {
    scope: Arc<Scope>,
    index: usize,
}

impl BoundHandle {
    fn file(&self) -> Result<&File, LimboError> {
        self.scope.verify(self.index)?;
        Ok(&self.scope.files[self.index].file)
    }
}

impl TursoFile for BoundHandle {
    // Admission holds the coordination lock and the exclusive main-inode lock for
    // the whole lifetime of this IO, so engine lock requests are already satisfied.
    fn lock_file(&self, _exclusive: bool) -> Result<(), LimboError> {
        Ok(())
    }
    fn unlock_file(&self) -> Result<(), LimboError> {
        Ok(())
    }
    fn pread(&self, pos: u64, c: Completion) -> Result<Completion, LimboError> {
        let file = self.file()?;
        let read = {
            let buf = c.as_read().buf().as_mut_slice();
            let mut filled = 0usize;
            while filled < buf.len() {
                let offset = pos
                    .checked_add(filled as u64)
                    .ok_or_else(|| LimboError::InternalError("read offset overflow".into()))?;
                match file.read_at(&mut buf[filled..], offset) {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(e) => return Err(io_failure("pread", e)),
                }
            }
            filled
        };
        c.complete(
            i32::try_from(read)
                .map_err(|_| LimboError::InternalError("read size overflow".into()))?,
        );
        Ok(c)
    }
    fn pwrite(
        &self,
        pos: u64,
        buffer: Arc<Buffer>,
        c: Completion,
    ) -> Result<Completion, LimboError> {
        let file = self.file()?;
        #[cfg(test)]
        faults::check_pwrite(self.index)?;
        let data = buffer.as_slice();
        file.write_all_at(data, pos)
            .map_err(|e| io_failure("pwrite", e))?;
        c.complete(
            i32::try_from(data.len())
                .map_err(|_| LimboError::InternalError("write size overflow".into()))?,
        );
        Ok(c)
    }
    fn sync(&self, c: Completion, sync_type: FileSyncType) -> Result<Completion, LimboError> {
        let file = self.file()?;
        match sync_type {
            FileSyncType::Fsync => file.sync_all(),
            #[cfg(target_os = "macos")]
            FileSyncType::FullFsync => file
                .sync_all()
                .and_then(|()| fs::fcntl_fullfsync(file).map_err(Into::into)),
            #[cfg(not(target_os = "macos"))]
            FileSyncType::FullFsync => file.sync_all(),
        }
        .map_err(|e| io_failure("sync", e))?;
        c.complete(0);
        Ok(c)
    }
    fn size(&self) -> Result<u64, LimboError> {
        Ok(self
            .file()?
            .metadata()
            .map_err(|e| io_failure("metadata", e))?
            .len())
    }
    fn truncate(&self, len: u64, c: Completion) -> Result<Completion, LimboError> {
        let file = self.file()?;
        #[cfg(test)]
        faults::check_truncate(self.index)?;
        file.set_len(len).map_err(|e| io_failure("truncate", e))?;
        c.complete(0);
        Ok(c)
    }
}

/// Deterministic test-only I/O fault injection for the current thread.
#[cfg(test)]
pub(super) mod faults {
    use super::LimboError;
    use std::cell::Cell;

    thread_local! {
        static MAIN_PWRITE: Cell<Option<u32>> = const { Cell::new(None) };
        static WAL_TRUNCATE: Cell<bool> = const { Cell::new(false) };
    }

    /// Fail the `nth` (1-based) subsequent write to the main database.
    pub(in crate::cache) fn fail_main_pwrite(nth: u32) {
        MAIN_PWRITE.with(|cell| cell.set(Some(nth)));
    }

    /// Fail the next truncation of the WAL.
    pub(in crate::cache) fn fail_next_wal_truncate() {
        WAL_TRUNCATE.with(|cell| cell.set(true));
    }

    /// Disarm every pending fault.
    pub(in crate::cache) fn clear() {
        MAIN_PWRITE.with(|cell| cell.set(None));
        WAL_TRUNCATE.with(|cell| cell.set(false));
    }

    pub(super) fn check_pwrite(index: usize) -> Result<(), LimboError> {
        if index != 0 {
            return Ok(());
        }
        MAIN_PWRITE.with(|cell| match cell.get() {
            Some(1) => {
                cell.set(None);
                Err(LimboError::InternalError("injected pwrite failure".into()))
            }
            Some(n) => {
                cell.set(Some(n - 1));
                Ok(())
            }
            None => Ok(()),
        })
    }

    pub(super) fn check_truncate(index: usize) -> Result<(), LimboError> {
        if index == 1 && WAL_TRUNCATE.with(|cell| cell.replace(false)) {
            return Err(LimboError::InternalError(
                "injected truncate failure".into(),
            ));
        }
        Ok(())
    }
}

pub(super) fn lock_main(file: &File) -> Result<(), CacheError> {
    let lock = libc::flock {
        l_start: 0x40000000,
        l_len: 512,
        l_pid: 0,
        l_type: libc::F_WRLCK as _,
        l_whence: libc::SEEK_SET as _,
    };
    fcntl(file.as_raw_fd(), FcntlArg::F_SETLK(&lock)).map_err(|_| CacheError::Busy)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture_dir(path: &std::path::Path) -> OwnedFd {
        fs::open(
            path,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap()
    }

    #[test]
    fn checked_open_accepts_regular_leaf_and_creates_regular_leaf() {
        let temp = tempfile::tempdir().unwrap();
        std::fs::write(temp.path().join("existing"), b"original").unwrap();
        let dir = fixture_dir(temp.path());
        let existing = checked_open(&dir, "existing", OFlags::RDONLY, Mode::empty(), None).unwrap();
        let mut bytes = [0; 8];
        assert_eq!(File::from(existing).read_at(&mut bytes, 0).unwrap(), 8);
        assert_eq!(&bytes, b"original");
        let created = checked_open(
            &dir,
            "created",
            OFlags::RDWR | OFlags::CREATE | OFlags::EXCL,
            Mode::from_raw_mode(0o600),
            None,
        )
        .unwrap();
        assert_eq!(
            FileType::from_raw_mode(fs::fstat(&created).unwrap().st_mode),
            FileType::RegularFile
        );
    }

    #[test]
    fn checked_open_refuses_named_fifo() {
        let temp = tempfile::tempdir().unwrap();
        nix::unistd::mkfifo(&temp.path().join("fifo"), nix::sys::stat::Mode::S_IRUSR).unwrap();
        let dir = fixture_dir(temp.path());
        assert!(matches!(
            checked_open(&dir, "fifo", OFlags::RDONLY, Mode::empty(), None),
            Err(CacheError::ForeignDatabase)
        ));
    }

    #[test]
    fn checked_open_refuses_fifo_substituted_after_inspection() {
        let temp = tempfile::tempdir().unwrap();
        let leaf = temp.path().join("leaf");
        let fifo = temp.path().join("fifo");
        std::fs::write(&leaf, b"original").unwrap();
        nix::unistd::mkfifo(&fifo, nix::sys::stat::Mode::S_IRUSR).unwrap();
        let dir = fixture_dir(temp.path());
        BEFORE_CHECKED_OPEN.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || {
                std::thread::spawn(move || std::fs::rename(fifo, leaf).unwrap())
                    .join()
                    .unwrap();
            }));
        });
        assert!(matches!(
            checked_open(&dir, "leaf", OFlags::RDONLY, Mode::empty(), None),
            Err(CacheError::ForeignDatabase)
        ));
        assert_eq!(
            FileType::from_raw_mode(
                fs::statat(&dir, "leaf", AtFlags::SYMLINK_NOFOLLOW)
                    .unwrap()
                    .st_mode
            ),
            FileType::Fifo
        );
    }

    #[test]
    fn checked_open_refuses_fifo_created_after_absent_inspection() {
        let temp = tempfile::tempdir().unwrap();
        let fifo = temp.path().join("fifo");
        let dir = fixture_dir(temp.path());
        BEFORE_CHECKED_OPEN.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || {
                std::thread::spawn(move || {
                    nix::unistd::mkfifo(&fifo, nix::sys::stat::Mode::S_IRUSR).unwrap();
                })
                .join()
                .unwrap();
            }));
        });
        assert!(matches!(
            checked_open(&dir, "fifo", OFlags::RDONLY, Mode::empty(), None),
            Err(CacheError::ForeignDatabase)
        ));
    }

    fn lock(fd: &impl AsRawFd) -> bool {
        let lock = libc::flock {
            l_start: 0x40000000,
            l_len: 512,
            l_pid: 0,
            l_type: libc::F_WRLCK as _,
            l_whence: libc::SEEK_SET as _,
        };
        fcntl(fd.as_raw_fd(), FcntlArg::F_SETLK(&lock)).is_ok()
    }

    #[test]
    fn blocked_alias_lock_child() {
        assert_child_lock(false);
    }

    #[test]
    fn available_alias_lock_child() {
        assert_child_lock(true);
    }

    fn assert_child_lock(expect: bool) {
        if !std::path::Path::new("alias-lock-fixture").is_file() {
            return;
        }
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open("contender")
            .unwrap();
        assert_eq!(lock(&file), expect);
        println!("alias lock checked");
    }

    fn check_child(root: &std::path::Path, available: bool) {
        let test = if available {
            "cache::bound_vfs::tests::available_alias_lock_child"
        } else {
            "cache::bound_vfs::tests::blocked_alias_lock_child"
        };
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", test, "--nocapture"])
            .current_dir(root)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{} {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains("alias lock checked"));
    }

    #[test]
    fn raced_alias_is_quarantined_until_owner_closes() {
        let temp = tempfile::tempdir().unwrap();
        let owner_path = temp.path().join("owner");
        let contender_path = temp.path().join("contender");
        std::fs::write(temp.path().join("alias-lock-fixture"), b"").unwrap();
        std::fs::write(&owner_path, b"owner").unwrap();
        std::fs::write(&contender_path, b"contender").unwrap();
        let dir = fs::open(
            temp.path(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .unwrap();
        let owner = Reservation::acquire(&dir, "owner").unwrap();
        let contender = Reservation::acquire(&dir, "contender").unwrap();
        let owner_fd =
            fs::openat(&dir, "owner", OFlags::RDWR | OFlags::CLOEXEC, Mode::empty()).unwrap();
        assert!(lock(&owner_fd));
        assert!(matches!(
            checked_open(
                &dir,
                "owner",
                OFlags::RDONLY | OFlags::CLOEXEC,
                Mode::empty(),
                Some(contender.identity())
            ),
            Err(CacheError::Busy)
        ));
        BEFORE_CHECKED_OPEN.with(|hook| {
            let owner_path = owner_path.clone();
            let contender_path = contender_path.clone();
            let saved = temp.path().join("saved");
            *hook.borrow_mut() = Some(Box::new(move || {
                std::fs::rename(&contender_path, saved).unwrap();
                std::fs::rename(owner_path, contender_path).unwrap();
            }));
        });
        assert!(matches!(
            checked_open(
                &dir,
                "contender",
                OFlags::RDONLY | OFlags::CLOEXEC,
                Mode::empty(),
                Some(contender.identity())
            ),
            Err(CacheError::Busy)
        ));
        check_child(temp.path(), false);
        drop(owner_fd);
        drop(owner);
        check_child(temp.path(), true);
        drop(contender);
    }
}
