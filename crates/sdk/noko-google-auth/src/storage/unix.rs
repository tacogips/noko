use super::{
    AclProbe, FsafeAclProbe, MAX_PRIVATE_FILE_BYTES, NoopStorageHooks, PrivateStorage,
    StorageError, StorageHooks, read_bounded,
};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags, RenameFlags};
use rustix::io::Errno;
use std::io::Write;
use std::os::fd::{AsFd, OwnedFd};
use std::path::{Component, Path};
use std::sync::Arc;

/// Descriptor-pinned private credential storage.
pub struct FsafePrivateStorage {
    probe: Arc<dyn AclProbe>,
    mutex: Arc<
        std::sync::Mutex<
            std::collections::HashMap<std::path::PathBuf, std::sync::Weak<tokio::sync::Mutex<()>>>,
        >,
    >,
    hooks: Arc<dyn StorageHooks>,
}

impl Default for FsafePrivateStorage {
    fn default() -> Self {
        Self {
            probe: Arc::new(FsafeAclProbe),
            mutex: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
            hooks: Arc::new(NoopStorageHooks),
        }
    }
}

fn io_error(error: Errno) -> StorageError {
    match error {
        Errno::NOENT => StorageError::NotFound,
        Errno::LOOP => StorageError::Symlink,
        _ => StorageError::Io(error.into()),
    }
}

fn retry<T>(mut f: impl FnMut() -> Result<T, Errno>) -> Result<T, Errno> {
    loop {
        match f() {
            Err(Errno::INTR) => continue,
            result => return result,
        }
    }
}

// Device and mode fields have different widths on supported Unix targets.
#[allow(clippy::unnecessary_cast)]
fn stat_dev(stat: &fs::Stat) -> u64 {
    stat.st_dev as u64
}

#[allow(clippy::unnecessary_cast)]
fn stat_mode(stat: &fs::Stat) -> u32 {
    stat.st_mode as u32
}

fn identity(fd: impl AsFd) -> Result<(u64, u64), StorageError> {
    let s = retry(|| fs::fstat(&fd)).map_err(io_error)?;
    Ok((stat_dev(&s), s.st_ino))
}

fn staging_metadata_valid(
    kind: FileType,
    uid: u32,
    euid: u32,
    mode: u32,
    _nlink: u64,
    restoring: bool,
) -> bool {
    kind == FileType::Directory
        && uid == euid
        && if restoring {
            mode & 0o477 == 0
        } else {
            mode & 0o777 == 0o700
        }
}

impl FsafePrivateStorage {
    /// Construct storage with an injected ACL probe.
    pub fn with_acl_probe(probe: Arc<dyn AclProbe>) -> Self {
        Self {
            probe,
            mutex: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
            hooks: Arc::new(NoopStorageHooks),
        }
    }

    /// Construct storage with injected ACL inspection and failure hooks.
    pub fn with_hooks(probe: Arc<dyn AclProbe>, hooks: Arc<dyn StorageHooks>) -> Self {
        Self {
            probe,
            mutex: Arc::new(std::sync::Mutex::new(std::collections::HashMap::new())),
            hooks,
        }
    }

    fn strict(&self, fd: impl AsFd, directory: bool) -> Result<(), StorageError> {
        let s = retry(|| fs::fstat(&fd)).map_err(io_error)?;
        let kind = match FileType::from_raw_mode(s.st_mode) {
            FileType::Directory => noko_fsafe::FileKind::Directory,
            FileType::RegularFile => noko_fsafe::FileKind::Regular,
            FileType::Symlink => noko_fsafe::FileKind::Symlink,
            _ => noko_fsafe::FileKind::Special,
        };
        let info = noko_fsafe::FileInfo {
            kind,
            size: s.st_size as u64,
            mode: stat_mode(&s),
            uid: s.st_uid,
            nlink: s.st_nlink as u64,
            identity: noko_fsafe::Identity {
                dev: stat_dev(&s),
                ino: s.st_ino,
            },
        };
        let policy = noko_fsafe::OwnerCheck {
            want_dir: directory,
            require_single_link: false,
            allowed_perm: None,
        };
        noko_fsafe::check_owner_policy(&info, &policy, rustix::process::geteuid().as_raw())
            .map_err(|error| match error {
                noko_fsafe::FsafeError::NotOwner => StorageError::NotOwner,
                noko_fsafe::FsafeError::PermissiveMode => StorageError::PermissiveMode,
                noko_fsafe::FsafeError::Symlink => StorageError::Symlink,
                _ => StorageError::InvalidPath,
            })?;
        if !directory && s.st_size as u64 > MAX_PRIVATE_FILE_BYTES {
            return Err(StorageError::TooLarge);
        }
        match self.probe.has_extended_acl(fd.as_fd()) {
            Ok(false) => Ok(()),
            Ok(true) => Err(StorageError::UnsafeAcl),
            Err(_) => Err(StorageError::AclUnverifiable),
        }
    }

    fn create_directory(
        &self,
        parent: &OwnedFd,
        name: &std::ffi::OsStr,
    ) -> Result<OwnedFd, StorageError> {
        self.staging_parent(parent)?;
        let temp = format!(".noko-dir-{}.tmp", uuid::Uuid::new_v4().simple());
        retry(|| fs::mkdirat(parent, temp.as_str(), Mode::from_raw_mode(0o700)))
            .map_err(io_error)?;
        let created =
            fs::statat(parent, temp.as_str(), AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
        let created_id = (created.st_dev as u64, created.st_ino);
        if FileType::from_raw_mode(created.st_mode) != FileType::Directory
            || created.st_uid != rustix::process::geteuid().as_raw()
            || created.st_mode & 0o077 != 0
        {
            return Err(StorageError::DirectoryIdentityChanged);
        }
        let mut staged_identity = Some(created_id);
        let result = (|| {
            self.hooks.before_staged_directory_open()?;
            let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
            let stage = match retry(|| fs::openat(parent, temp.as_str(), flags, Mode::empty())) {
                Ok(fd) => fd,
                Err(Errno::ACCESS) => {
                    #[cfg(target_os = "macos")]
                    let search = OFlags::from_bits_retain(0x4010_0000);
                    #[cfg(target_os = "linux")]
                    let search = OFlags::PATH | OFlags::DIRECTORY;
                    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
                    return Err(StorageError::AclUnverifiable);
                    #[cfg(any(target_os = "macos", target_os = "linux"))]
                    {
                        let pinned = retry(|| {
                            fs::openat(
                                parent,
                                temp.as_str(),
                                search | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                                Mode::empty(),
                            )
                        })
                        .map_err(io_error)?;
                        let before = fs::fstat(&pinned).map_err(io_error)?;
                        if !staging_metadata_valid(
                            FileType::from_raw_mode(before.st_mode),
                            before.st_uid,
                            rustix::process::geteuid().as_raw(),
                            before.st_mode as u32,
                            before.st_nlink as u64,
                            true,
                        ) {
                            return Err(StorageError::DirectoryIdentityChanged);
                        }
                        let id = identity(&pinned)?;
                        if id != created_id {
                            return Err(StorageError::DirectoryIdentityChanged);
                        }
                        staged_identity = Some(id);
                        #[cfg(target_os = "macos")]
                        retry(|| fs::fchmod(&pinned, Mode::from_raw_mode(0o700)))
                            .map_err(io_error)?;
                        #[cfg(target_os = "linux")]
                        {
                            use std::os::fd::AsRawFd;
                            let proc_path = format!("/proc/self/fd/{}", pinned.as_raw_fd());
                            retry(|| fs::chmod(proc_path.as_str(), Mode::from_raw_mode(0o700)))
                                .map_err(io_error)?;
                        }
                        let after = fs::fstat(&pinned).map_err(io_error)?;
                        if identity(&pinned)? != id || after.st_mode & 0o777 != 0o700 {
                            return Err(StorageError::DirectoryIdentityChanged);
                        }
                        let fd = retry(|| fs::openat(parent, temp.as_str(), flags, Mode::empty()))
                            .map_err(io_error)?;
                        if identity(&fd)? != id {
                            return Err(StorageError::DirectoryIdentityChanged);
                        }
                        fd
                    }
                }
                Err(error) => return Err(io_error(error)),
            };
            let meta = fs::fstat(&stage).map_err(io_error)?;
            if !staging_metadata_valid(
                FileType::from_raw_mode(meta.st_mode),
                meta.st_uid,
                rustix::process::geteuid().as_raw(),
                meta.st_mode as u32,
                meta.st_nlink as u64,
                false,
            ) {
                return Err(StorageError::DirectoryIdentityChanged);
            }
            let id = identity(&stage)?;
            if id != created_id {
                return Err(StorageError::DirectoryIdentityChanged);
            }
            staged_identity = Some(id);
            self.staging_parent(parent)?;
            match retry(|| {
                fs::renameat_with(parent, temp.as_str(), parent, name, RenameFlags::NOREPLACE)
            }) {
                Ok(()) => (),
                Err(Errno::EXIST) => return Err(StorageError::DirectoryIdentityChanged),
                Err(error) => return Err(io_error(error)),
            }
            retry(|| fs::fsync(parent)).map_err(io_error)?;
            let published =
                fs::statat(parent, name, AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
            if (published.st_dev as u64, published.st_ino) != id {
                return Err(StorageError::DirectoryIdentityChanged);
            }
            Ok(stage)
        })();
        if result.is_err()
            && let Some(id) = staged_identity
            && let Ok(s) = fs::statat(parent, temp.as_str(), AtFlags::SYMLINK_NOFOLLOW)
            && (stat_dev(&s), s.st_ino) == id
        {
            let _ = fs::unlinkat(parent, temp.as_str(), AtFlags::REMOVEDIR);
        }
        result
    }

    fn staging_parent(&self, fd: &OwnedFd) -> Result<(), StorageError> {
        let meta = fs::fstat(fd).map_err(io_error)?;
        if FileType::from_raw_mode(meta.st_mode) != FileType::Directory
            || meta.st_uid != rustix::process::geteuid().as_raw()
            || meta.st_mode & 0o022 != 0
        {
            return Err(StorageError::NotOwner);
        }
        match self.probe.staging_parent_acl_safe(fd.as_fd()) {
            Ok(true) => Ok(()),
            Ok(false) => Err(StorageError::UnsafeAcl),
            Err(_) => Err(StorageError::AclUnverifiable),
        }
    }

    fn open_directory(&self, path: &Path, create: bool) -> Result<OwnedFd, StorageError> {
        if !path.is_absolute() {
            return Err(StorageError::InvalidPath);
        }
        let mut dir = retry(|| {
            fs::open(
                "/",
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                Mode::empty(),
            )
        })
        .map_err(io_error)?;
        #[cfg(target_os = "macos")]
        let rewritten;
        #[cfg(target_os = "macos")]
        let path = {
            let root = fs::fstat(&dir).map_err(io_error)?;
            let alias = ["var", "tmp"]
                .into_iter()
                .find(|name| path.starts_with(Path::new("/").join(name)));
            if let Some(alias) = alias {
                let link = Path::new("/").join(alias);
                let info = fs::statat(&dir, alias, AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
                if FileType::from_raw_mode(info.st_mode) == FileType::Symlink {
                    if root.st_uid != 0
                        || root.st_mode & 0o022 != 0
                        || info.st_uid != 0
                        || std::fs::read_link(&link)? != Path::new("private").join(alias)
                    {
                        return Err(StorageError::Symlink);
                    }
                    rewritten = Path::new("/private").join(alias).join(
                        path.strip_prefix(&link)
                            .map_err(|_| StorageError::InvalidPath)?,
                    );
                    rewritten.as_path()
                } else {
                    path
                }
            } else {
                path
            }
        };
        for component in path.components() {
            let name = match component {
                Component::RootDir => continue,
                Component::Normal(name) => name,
                _ => return Err(StorageError::InvalidPath),
            };
            let opened = retry(|| {
                fs::openat(
                    &dir,
                    name,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            });
            dir = match opened {
                Err(Errno::NOENT) if create => self.create_directory(&dir, name),
                other => other.map_err(|error| {
                    if let Ok(s) = fs::statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW)
                        && FileType::from_raw_mode(s.st_mode) == FileType::Symlink
                    {
                        StorageError::Symlink
                    } else {
                        io_error(error)
                    }
                }),
            }?;
        }
        self.strict(&dir, true)?;
        Ok(dir)
    }

    fn parts(path: &Path) -> Result<(&Path, &std::ffi::OsStr), StorageError> {
        let parent = path.parent().ok_or(StorageError::InvalidPath)?;
        let leaf = path.file_name().ok_or(StorageError::InvalidPath)?;
        if !path.is_absolute()
            || !noko_fsafe::valid_component(std::os::unix::ffi::OsStrExt::as_bytes(leaf))
        {
            return Err(StorageError::InvalidPath);
        }
        Ok((parent, leaf))
    }

    fn open_file(&self, dir: &OwnedFd, leaf: &std::ffi::OsStr) -> Result<OwnedFd, StorageError> {
        let fd = retry(|| {
            fs::openat(
                dir,
                leaf,
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
        })
        .map_err(io_error)?;
        self.strict(&fd, false)?;
        Ok(fd)
    }

    fn write_pinned(
        &self,
        dir: &OwnedFd,
        parent: &Path,
        leaf: &std::ffi::OsStr,
        id: (u64, u64),
        data: &[u8],
    ) -> Result<(), StorageError> {
        if data.len() as u64 > MAX_PRIVATE_FILE_BYTES {
            return Err(StorageError::TooLarge);
        }
        match self.open_file(dir, leaf) {
            Ok(_) | Err(StorageError::NotFound) => (),
            Err(error) => return Err(error),
        }
        let tmp = format!(".noko-{}.tmp", uuid::Uuid::new_v4().simple());
        let fd = retry(|| {
            fs::openat(
                dir,
                tmp.as_str(),
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::from_raw_mode(0o600),
            )
        })
        .map_err(io_error)?;
        let temp_id = identity(&fd)?;
        let result = (|| {
            self.hooks.before_credential_fchmod()?;
            retry(|| fs::fchmod(&fd, Mode::from_raw_mode(0o600))).map_err(io_error)?;
            self.strict(&fd, false)?;
            let mut file = std::fs::File::from(fd);
            file.write_all(data)?;
            file.sync_all()?;
            self.hooks.before_credential_publish()?;
            let live = self
                .open_directory(parent, false)
                .map_err(|_| StorageError::DirectoryIdentityChanged)?;
            if identity(live)? != id {
                return Err(StorageError::DirectoryIdentityChanged);
            }
            retry(|| fs::renameat(dir, tmp.as_str(), dir, leaf)).map_err(io_error)?;
            retry(|| fs::fsync(dir)).map_err(io_error)?;
            Ok(())
        })();
        if result.is_err()
            && let Ok(s) = fs::statat(dir, tmp.as_str(), AtFlags::SYMLINK_NOFOLLOW)
            && (stat_dev(&s), s.st_ino) == temp_id
        {
            let _ = fs::unlinkat(dir, tmp.as_str(), AtFlags::empty());
        }
        result
    }
}

impl PrivateStorage for FsafePrivateStorage {
    fn read(&self, path: &Path) -> Result<Vec<u8>, StorageError> {
        let (parent, leaf) = Self::parts(path)?;
        let dir = self.open_directory(parent, false)?;
        let fd = self.open_file(&dir, leaf)?;
        self.hooks.after_credential_validation()?;
        let mut file = std::fs::File::from(fd);
        let result = read_bounded(&mut file);
        self.hooks.after_credential_read(&file)?;
        result.map_err(|error| {
            if error.kind() == std::io::ErrorKind::InvalidData {
                StorageError::TooLarge
            } else {
                StorageError::Io(error)
            }
        })
    }

    fn write(&self, path: &Path, data: &[u8]) -> Result<(), StorageError> {
        if data.len() as u64 > MAX_PRIVATE_FILE_BYTES {
            return Err(StorageError::TooLarge);
        }
        let (parent, leaf) = Self::parts(path)?;
        let dir = self.open_directory(parent, true)?;
        let id = identity(&dir)?;
        self.write_pinned(&dir, parent, leaf, id, data)
    }

    fn delete(&self, path: &Path) -> Result<(), StorageError> {
        let (parent, leaf) = Self::parts(path)?;
        let dir = self.open_directory(parent, false)?;
        let file = self.open_file(&dir, leaf)?;
        let stat = fs::statat(&dir, leaf, AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
        if (stat.st_dev as u64, stat.st_ino) != identity(file)? {
            return Err(StorageError::DirectoryIdentityChanged);
        }
        fs::unlinkat(&dir, leaf, AtFlags::empty()).map_err(io_error)
    }
}

/// An acquired persistent refresh lock and its pinned profile directory.
pub struct RefreshLock {
    _local: tokio::sync::OwnedMutexGuard<()>,
    dir: OwnedFd,
    _file: noko_flock::LockFile,
    storage: FsafePrivateStorage,
    path: std::path::PathBuf,
    id: (u64, u64),
}

impl RefreshLock {
    /// Read the token through the directory descriptor held by this lock.
    pub fn read(&self) -> Result<Vec<u8>, StorageError> {
        let (_, leaf) = FsafePrivateStorage::parts(&self.path)?;
        let file = self.storage.open_file(&self.dir, leaf)?;
        self.storage.hooks.after_credential_validation()?;
        let mut file = std::fs::File::from(file);
        let result = read_bounded(&mut file);
        self.storage.hooks.after_credential_read(&file)?;
        result.map_err(|e| {
            if e.kind() == std::io::ErrorKind::InvalidData {
                StorageError::TooLarge
            } else {
                StorageError::Io(e)
            }
        })
    }
    /// Publish the token through the directory descriptor held by this lock.
    pub fn write(&self, data: &[u8]) -> Result<(), StorageError> {
        let (parent, leaf) = FsafePrivateStorage::parts(&self.path)?;
        self.storage
            .write_pinned(&self.dir, parent, leaf, self.id, data)
    }
}

impl FsafePrivateStorage {
    /// Acquire the persistent lock associated with a token path.
    pub async fn lock_refresh(
        &self,
        path: &Path,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<RefreshLock, StorageError> {
        self.lock_refresh_with_recovery(path, cancel, || Ok(()))
            .await
    }

    /// Acquire the lock, run the credential store's recovery, and refuse any
    /// journal that remains. Recovery must operate on the same credential path.
    pub async fn lock_refresh_with_recovery(
        &self,
        path: &Path,
        cancel: tokio_util::sync::CancellationToken,
        recover: impl FnOnce() -> Result<(), StorageError>,
    ) -> Result<RefreshLock, StorageError> {
        let profile_mutex = {
            let mut entries = self
                .mutex
                .lock()
                .map_err(|_| StorageError::Io(std::io::Error::other("profile lock unavailable")))?;
            entries.retain(|_, weak| weak.strong_count() != 0);
            if let Some(existing) = entries.get(path).and_then(std::sync::Weak::upgrade) {
                existing
            } else {
                let mutex = Arc::new(tokio::sync::Mutex::new(()));
                entries.insert(path.to_owned(), Arc::downgrade(&mutex));
                mutex
            }
        };
        let local = tokio::select! {
            guard = profile_mutex.lock_owned() => guard,
            () = cancel.cancelled() => return Err(StorageError::Io(std::io::Error::other("lock cancelled"))),
        };
        let (parent, leaf) = Self::parts(path)?;
        let dir = self.open_directory(parent, true)?;
        let dir_id = identity(&dir)?;
        let mut name = leaf.to_os_string();
        name.push(".lock");
        let mut acquired = None;
        for _ in 0..4 {
            let opened = retry(|| {
                fs::openat(
                    &dir,
                    &name,
                    OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            });
            let fd = match opened {
                Ok(fd) => fd,
                Err(Errno::NOENT) => {
                    let tmp = format!(".noko-lock-{}.tmp", uuid::Uuid::new_v4().simple());
                    let fd = retry(|| {
                        fs::openat(
                            &dir,
                            tmp.as_str(),
                            OFlags::RDWR
                                | OFlags::CREATE
                                | OFlags::EXCL
                                | OFlags::NOFOLLOW
                                | OFlags::CLOEXEC,
                            Mode::from_raw_mode(0o600),
                        )
                    })
                    .map_err(io_error)?;
                    let tmp_id = identity(&fd)?;
                    let stage = (|| {
                        retry(|| fs::fchmod(&fd, Mode::from_raw_mode(0o600))).map_err(io_error)?;
                        self.validate_lock(&fd)?;
                        let stat = fs::fstat(&fd).map_err(io_error)?;
                        if stat.st_mode & 0o777 != 0o600 {
                            return Err(StorageError::PermissiveMode);
                        }
                        self.hooks.before_lock_publish()?;
                        if identity(self.open_directory(parent, false)?)? != dir_id {
                            return Err(StorageError::DirectoryIdentityChanged);
                        }
                        match retry(|| {
                            fs::renameat_with(
                                &dir,
                                tmp.as_str(),
                                &dir,
                                &name,
                                RenameFlags::NOREPLACE,
                            )
                        }) {
                            Ok(()) => {
                                retry(|| fs::fsync(&dir)).map_err(io_error)?;
                                Ok(true)
                            }
                            Err(Errno::EXIST) => Ok(false),
                            Err(error) => Err(io_error(error)),
                        }
                    })();
                    if !matches!(stage, Ok(true))
                        && let Ok(s) = fs::statat(&dir, tmp.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                        && (stat_dev(&s), s.st_ino) == tmp_id
                    {
                        let _ = fs::unlinkat(&dir, tmp.as_str(), AtFlags::empty());
                    }
                    if !stage? {
                        continue;
                    }
                    fd
                }
                Err(error) => return Err(io_error(error)),
            };
            self.validate_lock(&fd)?;
            let stat = fs::statat(&dir, &name, AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
            if (stat.st_dev as u64, stat.st_ino) != identity(&fd)? {
                return Err(StorageError::DirectoryIdentityChanged);
            }
            acquired = Some(fd);
            break;
        }
        let fd = acquired.ok_or(StorageError::DirectoryIdentityChanged)?;
        let file = noko_flock::LockFile::from_file(std::fs::File::from(fd));
        file.lock_async(
            noko_flock::LockMode::Exclusive,
            std::time::Duration::from_millis(25),
            cancel,
        )
        .await
        .map_err(|e| StorageError::Io(std::io::Error::other(e)))?;
        if identity(self.open_directory(parent, false)?)? != dir_id {
            return Err(StorageError::DirectoryIdentityChanged);
        }
        recover()?;
        let mut journal = std::ffi::OsString::from(".");
        journal.push(leaf);
        journal.push(".journal");
        match fs::statat(&dir, &journal, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Err(StorageError::RecoveryRequired),
            Err(Errno::NOENT) => (),
            Err(error) => return Err(io_error(error)),
        }
        Ok(RefreshLock {
            _local: local,
            dir,
            _file: file,
            storage: FsafePrivateStorage {
                probe: self.probe.clone(),
                mutex: self.mutex.clone(),
                hooks: self.hooks.clone(),
            },
            path: path.to_owned(),
            id: dir_id,
        })
    }

    /// Recheck a token under the persistent lock and refresh it only when due.
    ///
    /// The caller supplies the credential format's expiry decoder and refresh
    /// operation; neither operation needs to reopen the token path.
    pub async fn refresh_if_due<F, Fut>(
        &self,
        path: &Path,
        now: u64,
        expiry: impl FnOnce(&[u8]) -> Result<u64, StorageError>,
        refresh: F,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Vec<u8>, StorageError>
    where
        F: FnOnce(Vec<u8>) -> Fut,
        Fut: std::future::Future<Output = Result<Vec<u8>, StorageError>>,
    {
        let guard = self.lock_refresh(path, cancel.clone()).await?;
        let current = guard.read()?;
        if !crate::env::refresh_due(now, expiry(&current)?, 60) {
            return Ok(current);
        }
        let updated = tokio::select! {
            result = refresh(current) => result?,
            () = cancel.cancelled() => return Err(StorageError::Io(std::io::Error::other("refresh cancelled"))),
        };
        guard.write(&updated)?;
        Ok(updated)
    }

    fn validate_lock(&self, fd: &OwnedFd) -> Result<(), StorageError> {
        self.strict(fd, false)?;
        if fs::fstat(fd).map_err(io_error)?.st_nlink != 1 {
            return Err(StorageError::InvalidPath);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_link_staged_directories_are_accepted() {
        assert!(staging_metadata_valid(
            FileType::Directory,
            123,
            123,
            0o700,
            1,
            false
        ));
        assert!(staging_metadata_valid(
            FileType::Directory,
            123,
            123,
            0o300,
            1,
            true
        ));
    }
}
