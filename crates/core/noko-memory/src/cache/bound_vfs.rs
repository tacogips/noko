//! Scoped descriptor-backed SQLite bridge for admitted cache databases.
//!
//! Admission must reserve the main inode before opening it and must validate and
//! durably create the descriptors before constructing a scope.
use super::CacheError;
use nix::{
    fcntl::{FcntlArg, fcntl},
    libc,
};
use rusqlite::{Connection, OpenFlags};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
use sqlite_plugin::{
    flags::{AccessFlags, LockLevel, OpenKind, OpenOpts, ShmLockMode},
    vars::{SQLITE_CANTOPEN, SQLITE_IOERR},
    vfs::{RegisterOpts, Vfs, VfsHandle, VfsResult, register_static},
};
use std::{
    borrow::Cow,
    collections::HashMap,
    ffi::CString,
    fs::File,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::fs::FileExt,
    },
    path::PathBuf,
    ptr::NonNull,
    sync::{
        Arc, Mutex, OnceLock, Weak,
        atomic::{AtomicU64, Ordering},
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
static RUNTIME: OnceLock<Result<CacheVfsRuntime, ()>> = OnceLock::new();
type Slots = Arc<Mutex<HashMap<String, Weak<Scope>>>>;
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
/// This guard only covers opens performed here, not SQLite's native path opens.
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

struct BoundFile {
    file: Option<File>,
    name: String,
    identity: Option<(u64, u64)>,
}
struct Scope {
    root: PathBuf,
    dir: OwnedFd,
    root_identity: (u64, u64),
    files: [BoundFile; 3], // main, journal, WAL
}
impl Scope {
    fn verify(&self, index: usize) -> VfsResult<()> {
        let root = fs::statat(rustix::fs::CWD, &self.root, AtFlags::SYMLINK_NOFOLLOW)
            .map_err(|_| SQLITE_CANTOPEN)?;
        let held = fs::fstat(&self.dir).map_err(|_| SQLITE_CANTOPEN)?;
        if FileType::from_raw_mode(root.st_mode) != FileType::Directory
            || file_identity(&root) != self.root_identity
            || file_identity(&held) != self.root_identity
            || root.st_uid != rustix::process::geteuid().as_raw()
            || root.st_mode & 0o777 != 0o700
        {
            return Err(SQLITE_CANTOPEN);
        }
        let b = &self.files[index];
        let entry = match fs::statat(&self.dir, b.name.as_str(), AtFlags::SYMLINK_NOFOLLOW) {
            Ok(entry) => entry,
            Err(rustix::io::Errno::NOENT) if b.file.is_none() => return Ok(()),
            Err(_) => return Err(SQLITE_CANTOPEN),
        };
        let file = b.file.as_ref().ok_or(SQLITE_CANTOPEN)?;
        let fd = fs::fstat(file).map_err(|_| SQLITE_CANTOPEN)?;
        if FileType::from_raw_mode(entry.st_mode) != FileType::RegularFile
            || file_identity(&entry) != b.identity.ok_or(SQLITE_CANTOPEN)?
            || file_identity(&fd) != b.identity.ok_or(SQLITE_CANTOPEN)?
            || entry.st_nlink != 1
            || entry.st_uid != rustix::process::geteuid().as_raw()
            || index != 0 && entry.st_mode & 0o777 != 0o600
        {
            return Err(SQLITE_CANTOPEN);
        }
        Ok(())
    }
}
struct Lease {
    slots: Slots,
    key: String,
    _scope: Arc<Scope>,
}
impl Drop for Lease {
    fn drop(&mut self) {
        if let Ok(mut slots) = self.slots.lock() {
            slots.remove(&self.key);
        }
    }
}
/// The connection closes before the lease drops its descriptors and reservation.
pub(super) struct BoundConnection {
    pub(super) db: Connection,
    _lease: Lease,
}

/// A reusable explicitly owned registrar. SQLite retains only its weak slots.
#[derive(Clone)]
pub(super) struct CacheVfsRuntime {
    name: String,
    slots: Slots,
}
impl CacheVfsRuntime {
    /// SQLite registers one immutable bridge. Files enter it only through owned leases.
    pub(super) fn get() -> Result<&'static Self, CacheError> {
        RUNTIME
            .get_or_init(|| Self::new().map_err(|_| ()))
            .as_ref()
            .map_err(|_| CacheError::ForeignDatabase)
    }

    fn new() -> Result<Self, CacheError> {
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let name = format!("noko-cache-vfs-{id}");
        let slots = Arc::new(Mutex::new(HashMap::new()));
        register_static(
            CString::new(name.clone()).map_err(|_| CacheError::ForeignDatabase)?,
            Bridge {
                slots: slots.clone(),
            },
            RegisterOpts {
                make_default: false,
            },
        )
        .map_err(|_| CacheError::ForeignDatabase)?;
        Ok(Self { name, slots })
    }

    /// All descriptors must be validated against the admission snapshot before entry.
    pub(super) fn open(
        &self,
        root: PathBuf,
        dir: OwnedFd,
        names: [String; 3],
        files: [Option<File>; 3],
        reservation: &Reservation,
    ) -> Result<BoundConnection, CacheError> {
        let root_stat = fs::fstat(&dir).map_err(|e| CacheError::Io(e.into()))?;
        let mut iter = names.into_iter().zip(files);
        let mut next = || -> Result<BoundFile, CacheError> {
            let (name, file) = iter.next().ok_or(CacheError::ForeignDatabase)?;
            let identity = file
                .as_ref()
                .map(|file| fs::fstat(file).map(|stat| file_identity(&stat)))
                .transpose()
                .map_err(|e| CacheError::Io(e.into()))?;
            Ok(BoundFile {
                file,
                name,
                identity,
            })
        };
        let files = [next()?, next()?, next()?];
        if files[0].identity != Some(reservation.0) {
            return Err(CacheError::ForeignDatabase);
        }
        let scope = Arc::new(Scope {
            root,
            dir,
            root_identity: file_identity(&root_stat),
            files,
        });
        for i in 0..3 {
            scope.verify(i).map_err(|_| CacheError::ForeignDatabase)?;
        }
        lock_main(
            scope.files[0]
                .file
                .as_ref()
                .ok_or(CacheError::ForeignDatabase)?,
        )?;
        let key = format!("noko-cache-{}", NEXT_ID.fetch_add(1, Ordering::Relaxed));
        self.slots
            .lock()
            .map_err(|_| CacheError::Busy)?
            .insert(key.clone(), Arc::downgrade(&scope));
        let lease = Lease {
            slots: self.slots.clone(),
            key: key.clone(),
            _scope: scope,
        };
        let db = Connection::open_with_flags_and_vfs(
            &key,
            OpenFlags::SQLITE_OPEN_READ_WRITE,
            self.name.as_str(),
        )?;
        let mode: String = db.query_row("PRAGMA locking_mode=EXCLUSIVE", [], |r| r.get(0))?;
        if !mode.eq_ignore_ascii_case("exclusive") {
            return Err(CacheError::ForeignDatabase);
        }
        Ok(BoundConnection { db, _lease: lease })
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

struct Bridge {
    slots: Slots,
}
struct Handle {
    scope: Arc<Scope>,
    index: usize,
}
impl VfsHandle for Handle {
    fn readonly(&self) -> bool {
        false
    }
    fn in_memory(&self) -> bool {
        false
    }
}
impl Bridge {
    fn find(&self, path: &str) -> VfsResult<(Arc<Scope>, usize)> {
        let (key, index) = if let Some(key) = path.strip_suffix("-journal") {
            (key, 1)
        } else if let Some(key) = path.strip_suffix("-wal") {
            (key, 2)
        } else {
            (path, 0)
        };
        let scope = self
            .slots
            .lock()
            .map_err(|_| SQLITE_IOERR)?
            .get(key)
            .and_then(Weak::upgrade)
            .ok_or(SQLITE_CANTOPEN)?;
        scope.verify(index)?;
        Ok((scope, index))
    }
}
impl Vfs for Bridge {
    type Handle = Handle;
    fn canonical_path<'a>(&self, path: Cow<'a, str>) -> VfsResult<Cow<'a, str>> {
        Ok(path)
    }
    fn open(&self, path: Option<&str>, opts: OpenOpts) -> VfsResult<Handle> {
        if opts.delete_on_close() || opts.mode().is_readonly() {
            return Err(SQLITE_CANTOPEN);
        }
        let (scope, index) = self.find(path.ok_or(SQLITE_CANTOPEN)?)?;
        let expected = match opts.kind() {
            OpenKind::MainDb => 0,
            OpenKind::MainJournal => 1,
            OpenKind::Wal => 2,
            _ => return Err(SQLITE_CANTOPEN),
        };
        if index != expected || scope.files[index].file.is_none() {
            return Err(SQLITE_CANTOPEN);
        }
        Ok(Handle { scope, index })
    }
    fn delete(&self, path: &str) -> VfsResult<()> {
        let (scope, index) = self.find(path)?;
        if index == 0 {
            return Err(SQLITE_CANTOPEN);
        }
        let file = scope.files[index].file.as_ref().ok_or(SQLITE_CANTOPEN)?;
        file.set_len(0)
            .and_then(|()| file.sync_all())
            .map_err(|_| SQLITE_IOERR)
    }
    fn access(&self, path: &str, _: AccessFlags) -> VfsResult<bool> {
        let (scope, index) = self.find(path)?;
        match scope.files[index].file.as_ref() {
            Some(file) => Ok(file.metadata().map_err(|_| SQLITE_IOERR)?.len() > 0),
            None => Ok(false),
        }
    }
    fn file_size(&self, h: &mut Handle) -> VfsResult<usize> {
        h.scope.verify(h.index)?;
        usize::try_from(
            h.scope.files[h.index]
                .file
                .as_ref()
                .ok_or(SQLITE_CANTOPEN)?
                .metadata()
                .map_err(|_| SQLITE_IOERR)?
                .len(),
        )
        .map_err(|_| SQLITE_IOERR)
    }
    fn truncate(&self, h: &mut Handle, n: usize) -> VfsResult<()> {
        h.scope.verify(h.index)?;
        h.scope.files[h.index]
            .file
            .as_ref()
            .ok_or(SQLITE_CANTOPEN)?
            .set_len(n as u64)
            .map_err(|_| SQLITE_IOERR)
    }
    fn write(&self, h: &mut Handle, off: usize, data: &[u8]) -> VfsResult<usize> {
        h.scope.verify(h.index)?;
        h.scope.files[h.index]
            .file
            .as_ref()
            .ok_or(SQLITE_CANTOPEN)?
            .write_all_at(data, off as u64)
            .map_err(|_| SQLITE_IOERR)?;
        Ok(data.len())
    }
    fn read(&self, h: &mut Handle, off: usize, data: &mut [u8]) -> VfsResult<usize> {
        h.scope.verify(h.index)?;
        h.scope.files[h.index]
            .file
            .as_ref()
            .ok_or(SQLITE_CANTOPEN)?
            .read_at(data, off as u64)
            .map_err(|_| SQLITE_IOERR)
    }
    fn lock(&self, _: &mut Handle, _: LockLevel) -> VfsResult<()> {
        Ok(())
    }
    fn unlock(&self, _: &mut Handle, _: LockLevel) -> VfsResult<()> {
        Ok(())
    }
    fn check_reserved_lock(&self, _: &mut Handle) -> VfsResult<bool> {
        Ok(true)
    }
    fn sync(&self, h: &mut Handle) -> VfsResult<()> {
        h.scope.verify(h.index)?;
        h.scope.files[h.index]
            .file
            .as_ref()
            .ok_or(SQLITE_CANTOPEN)?
            .sync_all()
            .map_err(|_| SQLITE_IOERR)
    }
    fn close(&self, _: Handle) -> VfsResult<()> {
        Ok(())
    }
    fn device_characteristics(&self, _: &mut Handle) -> VfsResult<i32> {
        Ok(0)
    }
    fn shm_map(
        &self,
        _: &mut Handle,
        _: usize,
        _: usize,
        _: bool,
    ) -> VfsResult<Option<NonNull<u8>>> {
        Err(SQLITE_IOERR)
    }
    fn shm_lock(&self, _: &mut Handle, _: u32, _: u32, _: ShmLockMode) -> VfsResult<()> {
        Err(SQLITE_IOERR)
    }
    fn shm_unmap(&self, _: &mut Handle, _: bool) -> VfsResult<()> {
        Err(SQLITE_IOERR)
    }
    fn shm_barrier(&self, _: &mut Handle) {}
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
