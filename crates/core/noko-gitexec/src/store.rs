use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, OwnerCheck, PrivateDirOptions, Root, SyncMode, ensure_private_dir};
use std::path::{Path, PathBuf};

/// A failure in the private finalization store.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error("store entry already exists with different contents")]
    Collision,
}

/// A descriptor-pinned, private store for finalization records.
pub struct FinalizationStore {
    path: PathBuf,
    pub(crate) root: Root,
    pub(crate) binding: Option<crate::state_root::StoreBinding>,
}

impl FinalizationStore {
    /// Open the store, rejecting links and non-private directories.
    pub fn open(path: &Path, repository: &Path, reserved: &[PathBuf]) -> Result<Self, StoreError> {
        if !path.is_absolute() || !repository.is_absolute() {
            return Err(FsafeError::InvalidPath.into());
        }
        let resolved = noko_fsafe::realpath_longest_prefix(path)?;
        for other in std::iter::once(repository).chain(reserved.iter().map(PathBuf::as_path)) {
            let other = noko_fsafe::realpath_longest_prefix(other)?;
            if resolved.starts_with(&other) || other.starts_with(&resolved) {
                return Err(FsafeError::InvalidPath.into());
            }
        }
        ensure_private_dir(path, &PrivateDirOptions::default())?;
        let root = Root::open(path, true, None)?;
        for name in [
            "journals",
            "dispatched",
            "prepared",
            "links",
            "accepted",
            "terminal",
            "empty-hooks",
            "empty-home",
            "transport",
            "tmp",
        ] {
            ensure_private_dir(&path.join(name), &PrivateDirOptions::default())?;
            root.open_dir(name)?;
        }
        Ok(Self {
            path: path.to_owned(),
            root,
            binding: None,
        })
    }

    /// Verify the pinned state, store, common directory, and lock still occupy their paths.
    pub fn require_current(&self) -> Result<(), StoreError> {
        if let Some(binding) = &self.binding {
            let state = Root::open(&binding.state_path, true, None)?;
            crate::state_root::check_private(&state)?;
            let store = Root::open(&self.path, true, None)?;
            crate::state_root::check_private(&store)?;
            let common = Root::open(&binding.common_path, true, None)?;
            for (name, identity) in &binding.directories {
                let dir = self.root.open_dir(name)?;
                crate::state_root::check_private(&dir)?;
                if dir.identity() != *identity {
                    return Err(FsafeError::IdentityChanged.into());
                }
            }
            self.check_grafts(Some(binding.graft_identity))?;
            let expected = format!(
                "v1\n{}\n{}\n{}\n",
                binding
                    .common_path
                    .to_str()
                    .ok_or(FsafeError::InvalidPath)?,
                binding.common_identity.dev,
                binding.common_identity.ino
            );
            let actual = self.root.read_file_checked(
                "binding",
                expected.len() as u64,
                &OwnerCheck {
                    want_dir: false,
                    require_single_link: true,
                    allowed_perm: Some(0o600),
                },
            )?;
            if actual != expected.as_bytes() {
                return Err(FsafeError::IdentityChanged.into());
            }
            if state.identity() != binding.state_identity
                || store.identity() != binding.store_identity
                || common.identity() != binding.common_identity
                || self.root.stat_at("store.lock")?.info.identity != binding.lock_identity
            {
                return Err(FsafeError::IdentityChanged.into());
            }
        }
        Ok(())
    }

    pub(crate) fn require_repository(
        &self,
        repository: &crate::RepositoryIdentity,
    ) -> Result<(), StoreError> {
        self.require_current()?;
        let binding = self.binding.as_ref().ok_or(FsafeError::InvalidPath)?;
        if binding.common_path != repository.paths.common_dir
            || binding.common_identity != repository.common_identity()
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        repository.require_current()?;
        Ok(())
    }

    pub(crate) fn check_grafts(
        &self,
        expected: Option<noko_fsafe::Identity>,
    ) -> Result<noko_fsafe::Identity, StoreError> {
        let info = self.root.stat_at("empty-grafts")?.info;
        noko_fsafe::check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
            noko_fsafe::current_euid(),
        )?;
        if info.size != 0 || expected.is_some_and(|identity| identity != info.identity) {
            return Err(FsafeError::IdentityChanged.into());
        }
        self.root.read_file_checked(
            "empty-grafts",
            0,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )?;
        if self.root.stat_at("empty-grafts")?.info != info {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(info.identity)
    }

    pub(crate) fn graft_path(&self) -> Result<PathBuf, StoreError> {
        let binding = self.binding.as_ref().ok_or(FsafeError::InvalidPath)?;
        self.require_current()?;
        self.check_grafts(Some(binding.graft_identity))?;
        Ok(self.path.join("empty-grafts"))
    }

    /// Path used for child-process confinement.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Bind the dedicated hook directory. Callers must retain exclusive control of
    /// the private store for the lifetime of all child processes.
    pub fn empty_hooks(&self) -> Result<EmptyHooks, StoreError> {
        EmptyHooks::admit(&self.path.join("empty-hooks")).map_err(Into::into)
    }

    /// Acquire the advisory exclusive store lock; ownership lasts until dropped.
    pub fn lock(&self) -> Result<LockFile, StoreError> {
        self.require_current()?;
        let lock = self.open_lock()?;
        lock.lock(LockMode::Exclusive)?;
        self.require_current()?;
        Ok(lock)
    }

    /// Acquire without indefinite blocking, stopping when the host deadline or cancellation expires.
    pub fn lock_cancellable(
        &self,
        mut cancelled: impl FnMut() -> bool,
    ) -> Result<LockFile, StoreError> {
        self.require_current()?;
        let lock = self.open_lock()?;
        loop {
            if cancelled() {
                return Err(noko_flock::FlockError::Cancelled.into());
            }
            match lock.try_lock(LockMode::Exclusive) {
                Ok(true) => {
                    if cancelled() {
                        return Err(noko_flock::FlockError::Cancelled.into());
                    }
                    self.require_current()?;
                    return Ok(lock);
                }
                Ok(false) | Err(noko_flock::FlockError::WouldBlock) => {
                    std::thread::sleep(std::time::Duration::from_millis(10))
                }
                Err(error) => return Err(error.into()),
            }
        }
    }

    fn open_lock(&self) -> Result<LockFile, StoreError> {
        let (file, info) = self.root.open_lock_file("store.lock", 0o600)?;
        if self
            .binding
            .as_ref()
            .is_some_and(|binding| binding.lock_identity != info.identity)
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        noko_fsafe::check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
            noko_fsafe::current_euid(),
        )?;
        Ok(LockFile::from_file(file))
    }

    /// Read a private, bounded entry relative to the store.
    pub fn read(&self, relative: &str, max_bytes: u64) -> Result<Vec<u8>, StoreError> {
        self.require_current()?;
        Ok(self.root.read_file_checked(
            relative,
            max_bytes,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
        )?)
    }

    /// Publish bytes once; identical existing bytes are accepted.
    /// The caller must hold the store lock for the full transaction.
    pub fn create(&self, relative: &str, bytes: &[u8]) -> Result<(), StoreError> {
        self.require_current()?;
        let (parent, _) = noko_fsafe::split_leaf(relative)?;
        let temporary = format!("tmp/{}", uuid::Uuid::new_v4());
        self.root.write_atomic(&temporary, bytes, 0o600)?;
        let result = match self.root.rename_exclusive(&temporary, relative) {
            Ok(()) => {
                self.root
                    .open_dir(&parent)?
                    .sync_dir(SyncMode::StandardFsync)?;
                Ok(())
            }
            Err(FsafeError::AlreadyExists) => {
                let existing = self.read(relative, bytes.len() as u64);
                match existing {
                    Ok(existing) if existing == bytes => Ok(()),
                    Ok(_) | Err(StoreError::Filesystem(FsafeError::TooLarge)) => {
                        Err(StoreError::Collision)
                    }
                    Err(error) => Err(error),
                }
            }
            Err(error) => Err(error.into()),
        };
        let _ = self.root.remove_file(&temporary);
        result
    }
}

/// A private, empty hooks directory, rechecked before command construction.
pub struct EmptyHooks {
    path: PathBuf,
    identity: noko_fsafe::Identity,
}

impl EmptyHooks {
    fn admit(path: &Path) -> Result<Self, FsafeError> {
        let root = Root::open(path, true, None)?;
        let info = root.stat_at("")?.info;
        noko_fsafe::check_owner_policy(
            &info,
            &OwnerCheck {
                want_dir: true,
                require_single_link: false,
                allowed_perm: Some(0o700),
            },
            noko_fsafe::current_euid(),
        )?;
        if !root.inventory()?.is_empty() {
            return Err(FsafeError::InvalidPath);
        }
        Ok(Self {
            path: path.to_owned(),
            identity: root.identity(),
        })
    }

    pub(crate) fn require_current(&self) -> Result<&Path, FsafeError> {
        let current = Self::admit(&self.path)?;
        if current.identity != self.identity {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(&self.path)
    }
}
