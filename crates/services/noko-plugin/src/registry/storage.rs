use std::path::{Component, Path, PathBuf};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FileInfo, FsafeError, Identity, OwnerCheck, Root, SyncMode, current_euid};

use super::{
    INSTALLED_DIR, INSTALLED_JOURNAL, MAX_REGISTRY_BYTES, RegistryError, RegistrySnapshot, record,
};
use crate::manifest::PluginId;

const LOCK: &str = ".registry.lock";
const INDEX: &str = "registry.json";
const CONFIG_DIR: &str = "config";
const STATE_DIR: &str = "state";
const LOG_DIR: &str = "logs";
const STORAGE_DIRS: [&str; 4] = [INSTALLED_DIR, CONFIG_DIR, STATE_DIR, LOG_DIR];
const METADATA_POLICY: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

/// The paths derived from the store root and one validated plugin identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginStoragePaths {
    /// The host-owned installed plugin directory.
    pub installed: PathBuf,
    /// Plugin-owned configuration directory.
    pub config: PathBuf,
    /// Plugin-owned state directory.
    pub state: PathBuf,
    /// Directory for the plugin's structured log.
    pub logs: PathBuf,
}

impl PluginStoragePaths {
    /// The plugin's structured execution log path.
    pub fn log_file(&self) -> PathBuf {
        self.logs.join("plugin.jsonl")
    }
}

/// An opened plugin registry with a pinned scope root and persistent lock identity.
pub struct PluginStore {
    path: PathBuf,
    root: Root,
    lock_identity: Identity,
}

impl PluginStore {
    /// Initialize or reopen a scope. Missing directory components are created privately.
    pub fn create(path: &Path) -> Result<Self, RegistryError> {
        Self::open_at(path, true)
    }

    /// Open an existing scope without creating any files or directories.
    pub fn open(path: &Path) -> Result<Self, RegistryError> {
        Self::open_at(path, false)
    }

    fn open_at(path: &Path, create: bool) -> Result<Self, RegistryError> {
        record::validate_absolute_path(path).map_err(|_| RegistryError::InvalidStorage)?;
        let root = if create {
            create_scope(path)?
        } else {
            Root::open(path, true, None)?
        };
        require_private_dir(&root)?;
        let lock_info = match root.stat_at(LOCK) {
            Ok(stat) => stat.info,
            Err(error) if create && not_found(&error) => {
                match root.stat_at(INDEX) {
                    Ok(_) => match root.stat_at(LOCK) {
                        // Another initializer may have published the lock since our first lookup.
                        Ok(stat) => stat.info,
                        Err(error) if not_found(&error) => {
                            return Err(RegistryError::InvalidStorage);
                        }
                        Err(error) => return Err(error.into()),
                    },
                    Err(error) if not_found(&error) => root.open_lock_file(LOCK, 0o600)?.1,
                    Err(error) => return Err(error.into()),
                }
            }
            Err(error) => return Err(error.into()),
        };
        validate_lock_info(&lock_info)?;
        let store = Self {
            path: path.to_path_buf(),
            root,
            lock_identity: lock_info.identity,
        };
        let _lock = store.lock(if create {
            LockMode::Exclusive
        } else {
            LockMode::Shared
        })?;
        for directory in STORAGE_DIRS {
            if create {
                ensure_private_child(&store.root, directory)?;
            } else {
                require_private_dir(&store.root.open_dir(directory)?)?;
            }
        }
        store.require_current()?;
        Ok(store)
    }

    /// The configured absolute scope directory.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Return the deterministic storage paths for a validated identifier.
    pub fn paths(&self, id: &PluginId) -> PluginStoragePaths {
        PluginStoragePaths {
            installed: record::installed_path(&self.path, id),
            config: self.path.join(CONFIG_DIR).join(id.as_str()),
            state: self.path.join(STATE_DIR).join(id.as_str()),
            logs: self.path.join(LOG_DIR).join(id.as_str()),
        }
    }

    /// Create or verify private per-plugin config, state and log directories.
    pub fn prepare_data_dirs(&self, id: &PluginId) -> Result<PluginStoragePaths, RegistryError> {
        let _lock = self.lock(LockMode::Exclusive)?;
        require_no_installed_journal(&self.root)?;
        self.prepare_data_dirs_locked(id)
    }

    // The caller must hold this store's exclusive registry lock.
    pub(crate) fn prepare_data_dirs_locked(
        &self,
        id: &PluginId,
    ) -> Result<PluginStoragePaths, RegistryError> {
        self.require_current()?;
        for directory in [CONFIG_DIR, STATE_DIR, LOG_DIR] {
            let parent = self.root.open_dir(directory)?;
            require_private_dir(&parent)?;
            let child = ensure_private_child(&parent, id.as_str())?;
            if self.root.open_dir(directory)?.identity() != parent.identity()
                || parent.open_dir(id.as_str())?.identity() != child.identity()
            {
                return Err(RegistryError::InvalidStorage);
            }
        }
        self.require_current()?;
        Ok(self.paths(id))
    }

    /// Read one consistent registry snapshot under the shared process lock.
    pub fn read(&self) -> Result<RegistrySnapshot, RegistryError> {
        let _lock = self.lock(LockMode::Shared)?;
        require_no_installed_journal(&self.root)?;
        let snapshot = self.read_locked()?;
        self.require_current()?;
        Ok(snapshot)
    }

    /// Load, modify and atomically write the index under one exclusive process lock.
    ///
    /// Returning an error from the callback leaves registry bytes as they were.
    pub fn update<T>(
        &self,
        update: impl FnOnce(&mut RegistrySnapshot) -> Result<T, RegistryError>,
    ) -> Result<T, RegistryError> {
        self.update_installed(|root, snapshot| {
            require_no_installed_journal(root)?;
            update(snapshot)
        })
    }

    pub(crate) fn update_installed<T, E>(
        &self,
        update: impl FnOnce(&Root, &mut RegistrySnapshot) -> Result<T, E>,
    ) -> Result<T, E>
    where
        E: From<RegistryError>,
    {
        self.update_installed_and_finalize(update, |_, _| Ok(()))
    }

    pub(crate) fn update_installed_and_finalize<T, E>(
        &self,
        update: impl FnOnce(&Root, &mut RegistrySnapshot) -> Result<T, E>,
        finalize: impl FnOnce(&Root, &RegistrySnapshot) -> Result<(), E>,
    ) -> Result<T, E>
    where
        E: From<RegistryError>,
    {
        let _lock = self.lock(LockMode::Exclusive)?;
        let original = self.read_locked()?;
        let mut snapshot = original.clone();
        let result = match update(&self.root, &mut snapshot) {
            Ok(result) => result,
            Err(error) => {
                finalize(&self.root, &original)?;
                return Err(error);
            }
        };
        self.require_current()?;
        if snapshot != original {
            let bytes = snapshot.encode(&self.path)?;
            if let Err(error) = self.root.write_atomic(INDEX, &bytes, 0o600) {
                let write_error = RegistryError::Filesystem(error);
                if self.require_current().is_ok()
                    && self
                        .read_locked()
                        .as_ref()
                        .is_ok_and(|current| current == &original)
                {
                    return Err(write_error.into());
                }
                return Err(RegistryError::PublicationUncertain(Box::new(write_error)).into());
            }
            self.require_current()
                .map_err(|error| RegistryError::PublicationUncertain(Box::new(error)))?;
        }
        finalize(&self.root, &snapshot)?;
        Ok(result)
    }

    fn read_locked(&self) -> Result<RegistrySnapshot, RegistryError> {
        let bytes = match self
            .root
            .read_file_checked(INDEX, MAX_REGISTRY_BYTES, &METADATA_POLICY)
        {
            Ok(bytes) => bytes,
            Err(error) if not_found(&error) => return Ok(RegistrySnapshot::default()),
            Err(FsafeError::TooLarge) => return Err(RegistryError::Limit),
            Err(error) => return Err(error.into()),
        };
        RegistrySnapshot::decode(&bytes, &self.path)
    }

    fn require_current(&self) -> Result<(), RegistryError> {
        self.root.require_identity()?;
        let configured = Root::open(&self.path, true, None)?;
        if configured.identity() != self.root.identity() {
            return Err(RegistryError::InvalidStorage);
        }
        require_private_dir(&self.root)?;
        let info = self.root.stat_at(LOCK)?.info;
        if info.identity != self.lock_identity {
            return Err(RegistryError::InvalidStorage);
        }
        validate_lock_info(&info)
    }

    fn lock(&self, mode: LockMode) -> Result<LockFile, RegistryError> {
        self.require_current()?;
        let lock = open_existing_lock(&self.root, self.lock_identity, mode)?;
        lock.lock(mode)?;
        self.require_current()?;
        Ok(lock)
    }
}

fn create_scope(path: &Path) -> Result<Root, RegistryError> {
    let mut current = Root::open(Path::new("/"), true, None)?;
    for component in path.components() {
        if let Component::Normal(name) = component {
            current = open_or_create_child(
                &current,
                name.to_str().ok_or(RegistryError::InvalidStorage)?,
            )?;
        }
    }
    Ok(current)
}

fn open_or_create_child(root: &Root, name: &str) -> Result<Root, RegistryError> {
    match root.open_dir(name) {
        Ok(child) => Ok(child),
        Err(error) if not_found(&error) => {
            match root.mkdir_at(name, 0o700) {
                Ok(()) => root.sync_dir(SyncMode::StandardFsync)?,
                Err(error) if already_exists(&error) => {}
                Err(error) => return Err(error.into()),
            }
            Ok(root.open_dir(name)?)
        }
        Err(error) => Err(error.into()),
    }
}

fn ensure_private_child(root: &Root, name: &str) -> Result<Root, RegistryError> {
    let child = open_or_create_child(root, name)?;
    require_private_dir(&child)?;
    Ok(child)
}

fn require_private_dir(root: &Root) -> Result<(), RegistryError> {
    noko_fsafe::check_owner_policy(
        &root.stat_at("")?.info,
        &OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        current_euid(),
    )?;
    require_no_directory_acl(root)
}

#[cfg(unix)]
fn require_no_directory_acl(root: &Root) -> Result<(), RegistryError> {
    if noko_fsafe::has_extended_acl(open_dir_fd(root)?)? {
        return Err(RegistryError::InvalidStorage);
    }
    Ok(())
}

#[cfg(not(unix))]
fn require_no_directory_acl(_root: &Root) -> Result<(), RegistryError> {
    Err(FsafeError::Unsupported.into())
}

fn validate_lock_info(info: &FileInfo) -> Result<(), RegistryError> {
    noko_fsafe::check_owner_policy(info, &METADATA_POLICY, current_euid())?;
    if info.nlink != 1 {
        return Err(RegistryError::InvalidStorage);
    }
    Ok(())
}

#[cfg(unix)]
fn open_dir_fd(root: &Root) -> Result<std::fs::File, RegistryError> {
    use rustix::fs::{self, Mode, OFlags};
    use std::os::unix::fs::MetadataExt;

    let directory = std::fs::File::from(
        fs::open(
            root.stable_path()?,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|error| syscall_error("open registry directory", error))?,
    );
    let stat = directory
        .metadata()
        .map_err(|error| syscall_error("stat registry directory", error))?;
    if (stat.dev(), stat.ino()) != (root.identity().dev, root.identity().ino) {
        return Err(RegistryError::InvalidStorage);
    }
    Ok(directory)
}

#[cfg(unix)]
fn open_existing_lock(
    root: &Root,
    identity: Identity,
    mode: LockMode,
) -> Result<LockFile, RegistryError> {
    use rustix::fs::{self, Mode, OFlags};
    use std::os::unix::fs::MetadataExt;

    let access = match mode {
        LockMode::Shared => OFlags::RDONLY,
        LockMode::Exclusive => OFlags::RDWR,
    };
    let file = std::fs::File::from(
        fs::openat(
            open_dir_fd(root)?,
            LOCK,
            access | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|error| syscall_error("open registry lock", error))?,
    );
    let stat = file
        .metadata()
        .map_err(|error| syscall_error("stat registry lock", error))?;
    if !stat.is_file()
        || (stat.dev(), stat.ino()) != (identity.dev, identity.ino)
        || stat.mode() & 0o7777 != 0o600
        || stat.uid() != current_euid()
        || stat.nlink() != 1
        || noko_fsafe::has_extended_acl(&file)?
    {
        return Err(RegistryError::InvalidStorage);
    }
    Ok(LockFile::from_file(file))
}

#[cfg(not(unix))]
fn open_existing_lock(
    _root: &Root,
    _identity: Identity,
    _mode: LockMode,
) -> Result<LockFile, RegistryError> {
    Err(FsafeError::Unsupported.into())
}

#[cfg(unix)]
fn syscall_error(operation: &'static str, error: impl Into<std::io::Error>) -> FsafeError {
    FsafeError::Io {
        op: operation,
        path: String::new(),
        source: error.into(),
    }
}

fn not_found(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}

fn already_exists(error: &FsafeError) -> bool {
    matches!(error, FsafeError::AlreadyExists)
        || matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::AlreadyExists)
}

#[cfg(all(test, unix))]
mod tests {
    use std::sync::Arc;

    use noko_fsafe::{FaultHooks, FaultPoint};
    use url::Url;

    use super::*;
    use crate::registry::{ManifestDigest, PluginRecord};

    struct Fault(FaultPoint);

    impl FaultHooks for Fault {
        fn at(&self, point: FaultPoint, relative: &str) -> Result<(), FsafeError> {
            if point == self.0 && relative == INDEX {
                return Err(FsafeError::Unsupported);
            }
            Ok(())
        }
    }

    #[test]
    fn registry_fault_classifies_failure_before_and_after_atomic_publication() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap().join("plugins");
        let mut store = PluginStore::create(&path).unwrap();
        let make_record = |name: &str| {
            PluginRecord::installed(
                PluginId::parse(name).unwrap(),
                &path,
                Url::parse("https://example.invalid/fixture").unwrap(),
                "2025-01-02T03:04:05Z".parse().unwrap(),
                ManifestDigest::of(b"fixture manifest"),
            )
            .unwrap()
        };
        store
            .update(|records| records.insert(make_record("before")))
            .unwrap();
        let old = std::fs::read(path.join(INDEX)).unwrap();
        store.root =
            Root::open(&path, true, Some(Arc::new(Fault(FaultPoint::BeforeRename)))).unwrap();
        assert!(matches!(
            store.update(|records| records.insert(make_record("second"))),
            Err(RegistryError::Filesystem(FsafeError::Unsupported))
        ));
        assert_eq!(std::fs::read(path.join(INDEX)).unwrap(), old);

        store.root = Root::open(
            &path,
            true,
            Some(Arc::new(Fault(FaultPoint::BeforeDirSync))),
        )
        .unwrap();
        assert!(matches!(
            store.update(|records| records.insert(make_record("second"))),
            Err(RegistryError::PublicationUncertain(_))
        ));
        let recovered = PluginStore::open(&path).unwrap().read().unwrap();
        assert_eq!(recovered.records().count(), 2);
    }
}

fn require_no_installed_journal(root: &Root) -> Result<(), RegistryError> {
    match root.stat_at(INSTALLED_JOURNAL) {
        Ok(_) => Err(RegistryError::PendingInstalledTransaction),
        Err(error) if not_found(&error) => Ok(()),
        Err(error) => Err(error.into()),
    }
}
