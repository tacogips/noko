//! Daemon-local deterministic custody stores for admitted common directories.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_fsafe::{FsafeError, Identity, OwnerCheck, PrivateDirOptions, Root, ensure_private_dir};

use crate::{ConfigBinding, FinalizationStore, RepositoryIdentity, RepositoryLayout, StoreError};

/// A private state root controlled by one daemon installation.
/// Independent roots or installations are not coordinated by this type.
pub struct GitStateRoot {
    path: PathBuf,
    root: Root,
}

pub(crate) struct StoreBinding {
    pub state_path: PathBuf,
    pub state_identity: Identity,
    pub common_path: PathBuf,
    pub common_identity: Identity,
    pub store_identity: Identity,
    pub lock_identity: Identity,
    pub graft_identity: Identity,
    pub directories: Vec<(String, Identity)>,
}

impl GitStateRoot {
    /// Open a daemon-controlled private root outside all reserved trees.
    pub fn open(path: &Path, reserved: &[PathBuf]) -> Result<Self, StoreError> {
        if !path.is_absolute() {
            return Err(FsafeError::InvalidPath.into());
        }
        let resolved = noko_fsafe::realpath_longest_prefix(path)?;
        for other in reserved {
            let other = noko_fsafe::realpath_longest_prefix(other)?;
            if resolved.starts_with(&other) || other.starts_with(&resolved) {
                return Err(FsafeError::InvalidPath.into());
            }
        }
        ensure_private_dir(path, &PrivateDirOptions::default())?;
        let root = Root::open(path, true, None)?;
        check_private(&root)?;
        Ok(Self {
            path: path.to_owned(),
            root,
        })
    }

    /// Open the common directory's shared journal store for a verified repository.
    pub fn store(
        &self,
        repository: &RepositoryIdentity,
        reserved: &[PathBuf],
    ) -> Result<FinalizationStore, StoreError> {
        repository.require_current()?;
        self.require_current()?;
        let store = self.store_for_layout(
            &repository.paths.top_level,
            &repository.paths.common_dir,
            repository.common_identity(),
            reserved,
            &mut || false,
        )?;
        repository.require_current()?;
        Ok(store)
    }

    /// Acquire a store before discovery using an admitted layout and its exact configuration.
    pub fn bootstrap(
        &self,
        layout: &RepositoryLayout,
        config: &ConfigBinding,
        reserved: &[PathBuf],
        mut cancelled: impl FnMut() -> bool,
    ) -> Result<BootstrapStore, StoreError> {
        if cancelled() {
            return Err(noko_flock::FlockError::Cancelled.into());
        }
        layout.require_current()?;
        if ConfigBinding::admit(layout)? != *config {
            return Err(FsafeError::IdentityChanged.into());
        }
        let common_identity = Root::open(layout.common_dir(), true, None)?.identity();
        let store = self.store_for_layout(
            layout.top_level(),
            layout.common_dir(),
            common_identity,
            reserved,
            &mut cancelled,
        )?;
        let lock = store.lock_cancellable(cancelled)?;
        layout.require_current()?;
        if ConfigBinding::admit(layout)? != *config {
            return Err(FsafeError::IdentityChanged.into());
        }
        let hooks = store.empty_hooks()?;
        let graft = store.graft_path()?;
        Ok(BootstrapStore {
            store,
            custody: BootstrapCustody {
                lock: Arc::new(lock),
            },
            hooks,
            graft,
            layout: layout.clone(),
            config: config.clone(),
        })
    }

    fn store_for_layout(
        &self,
        top_level: &Path,
        common_path: &Path,
        expected_common: Identity,
        reserved: &[PathBuf],
        cancelled: &mut impl FnMut() -> bool,
    ) -> Result<FinalizationStore, StoreError> {
        self.require_current()?;
        for other in std::iter::once(top_level)
            .chain(std::iter::once(common_path))
            .chain(reserved.iter().map(PathBuf::as_path))
        {
            let other = noko_fsafe::realpath_longest_prefix(other)?;
            if self.path.starts_with(&other) || other.starts_with(&self.path) {
                return Err(FsafeError::InvalidPath.into());
            }
        }
        let common = Root::open(common_path, true, None)?;
        let common_identity = common.identity();
        if common_identity != expected_common {
            return Err(FsafeError::IdentityChanged.into());
        }
        let common_text = common_path.to_str().ok_or(FsafeError::InvalidPath)?;
        let name = crate::commit::digest(common_text.as_bytes());
        let path = self.path.join(name);
        let mut exclusions = reserved.to_vec();
        exclusions.push(common_path.to_owned());
        let mut store = FinalizationStore::open(&path, top_level, &exclusions)?;
        let lock = store.lock_cancellable(cancelled)?;
        let binding = format!(
            "v1\n{}\n{}\n{}\n",
            common_text, common_identity.dev, common_identity.ino
        );
        match store.root.stat_at("binding") {
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                store.create("empty-grafts", b"")?;
            }
            Ok(_) => {}
            Err(error) => return Err(error.into()),
        }
        let graft_identity = store.check_grafts(None)?;
        store.create("binding", binding.as_bytes())?;
        let lock_identity = store.root.stat_at("store.lock")?.info.identity;
        let directories = [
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
        ]
        .iter()
        .map(|name| {
            let dir = store.root.open_dir(name)?;
            check_private(&dir)?;
            Ok(((*name).to_owned(), dir.identity()))
        })
        .collect::<Result<Vec<_>, FsafeError>>()?;
        store.binding = Some(StoreBinding {
            state_path: self.path.clone(),
            state_identity: self.root.identity(),
            common_path: common_path.to_owned(),
            common_identity,
            store_identity: store.root.identity(),
            lock_identity,
            graft_identity,
            directories,
        });
        store.require_current()?;
        drop(lock);
        Ok(store)
    }

    fn require_current(&self) -> Result<(), StoreError> {
        let current = Root::open(&self.path, true, None)?;
        check_private(&current)?;
        if current.identity() != self.root.identity() {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }
}

/// Store custody held throughout trusted discovery. The caller must ensure each
/// runner invocation enforces its deadline and confirms all children have exited.
/// The advisory lock does not exclude uncooperative same-UID writers.
pub struct BootstrapStore {
    store: FinalizationStore,
    custody: BootstrapCustody,
    hooks: crate::EmptyHooks,
    graft: PathBuf,
    layout: RepositoryLayout,
    config: ConfigBinding,
}

/// Opaque shared ownership of one bootstrap store's exclusive advisory lock.
///
/// A supervisor must retain this handle until every child started under this
/// custody has been confirmed exited, including after discovery fails. The
/// handle pins the lock only; it does not prove child termination or authorize
/// operations on a store. Independent state roots are not coordinated.
#[derive(Clone)]
pub struct BootstrapCustody {
    pub(crate) lock: Arc<noko_flock::LockFile>,
}

impl BootstrapStore {
    /// Retain the same exclusive lock independently of discovery or this store.
    /// Obtain a handle before starting any child, and retain it until all such
    /// children are confirmed exited, even if discovery returns an error.
    #[must_use]
    pub fn custody(&self) -> BootstrapCustody {
        self.custody.clone()
    }

    /// Discover under store custody and return the matching identity and store.
    pub fn discover(
        self,
        git: &crate::TrustedGitExecutable,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<(RepositoryIdentity, FinalizationStore), StoreError> {
        let (repository, store, _) = self.discover_parts(git, deadline, run)?;
        Ok((repository, store))
    }

    /// Discover while retaining the same lock for subsequent finalization.
    pub fn discover_locked(
        self,
        git: &crate::TrustedGitExecutable,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<BootstrapFinalization, StoreError> {
        let (repository, store, custody) = self.discover_parts(git, deadline, run)?;
        Ok(BootstrapFinalization {
            repository,
            store,
            custody,
        })
    }

    fn discover_parts(
        self,
        git: &crate::TrustedGitExecutable,
        deadline: noko_clock::InstantUtc,
        run: &mut impl FnMut(noko_procrun::CommandSpec) -> Result<noko_procrun::RunResult, FsafeError>,
    ) -> Result<(RepositoryIdentity, FinalizationStore, BootstrapCustody), StoreError> {
        let graft = self
            .graft
            .to_str()
            .ok_or(FsafeError::InvalidPath)?
            .to_owned();
        let mut confined = |mut spec: noko_procrun::CommandSpec| {
            self.store
                .require_current()
                .map_err(|_| FsafeError::IdentityChanged)?;
            self.hooks.require_current()?;
            spec.env.push(("GIT_GRAFT_FILE".into(), graft.clone()));
            let result = run(spec);
            self.store
                .require_current()
                .map_err(|_| FsafeError::IdentityChanged)?;
            self.hooks.require_current()?;
            result
        };
        let repository = RepositoryIdentity::discover_trusted(
            &self.layout,
            &self.config,
            git,
            &self.hooks,
            deadline,
            &mut confined,
        )?;
        repository.require_bootstrap(&self.layout, &self.config)?;
        self.store.require_repository(&repository)?;
        Ok((repository, self.store, self.custody))
    }
}

/// Admitted repository and its exact store lock, retained after trusted discovery.
pub struct BootstrapFinalization {
    pub(crate) repository: RepositoryIdentity,
    pub(crate) store: FinalizationStore,
    pub(crate) custody: BootstrapCustody,
}

impl BootstrapFinalization {
    /// Repository identity obtained under this lock.
    pub fn repository(&self) -> &RepositoryIdentity {
        &self.repository
    }

    /// Store bound to this repository and held lock.
    pub fn store(&self) -> &FinalizationStore {
        &self.store
    }
}

pub(crate) fn check_private(root: &Root) -> Result<(), FsafeError> {
    noko_fsafe::check_owner_policy(
        &root.stat_at("")?.info,
        &OwnerCheck {
            want_dir: true,
            require_single_link: false,
            allowed_perm: Some(0o700),
        },
        noko_fsafe::current_euid(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::RepositoryPaths;
    use std::fs;

    fn worktree(base: &Path, name: &str, common: &Path) -> RepositoryIdentity {
        let tree = base.join(name);
        let git = common.join("worktrees").join(name);
        fs::create_dir_all(&tree).unwrap();
        fs::create_dir_all(&git).unwrap();
        fs::write(tree.join(".git"), format!("gitdir: {}\n", git.display())).unwrap();
        fs::write(
            git.join("gitdir"),
            format!("{}\n", tree.join(".git").display()),
        )
        .unwrap();
        fs::write(git.join("commondir"), format!("{}\n", common.display())).unwrap();
        fs::write(git.join("index"), b"index").unwrap();
        let paths = RepositoryPaths {
            top_level: tree.clone(),
            git_dir: git.clone(),
            common_dir: common.to_owned(),
            objects: common.join("objects"),
            index: git.join("index"),
            object_format: "sha1".into(),
        };
        RepositoryIdentity::admit(&tree, paths.clone(), paths).unwrap()
    }

    #[test]
    fn shared_and_distinct_common_directories_and_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let common = base.join("common");
        let other = base.join("other-common");
        fs::create_dir_all(common.join("objects")).unwrap();
        fs::create_dir_all(other.join("objects")).unwrap();
        let a = worktree(&base, "a", &common);
        let b = worktree(&base, "b", &common);
        let c = worktree(&base, "c", &other);
        let root = GitStateRoot::open(&base.join("state"), &[]).unwrap();
        let first = root.store(&a, &[]).unwrap();
        let second = root.store(&b, &[]).unwrap();
        let third = root.store(&c, &[]).unwrap();
        assert_eq!(first.path(), second.path());
        assert_ne!(first.path(), third.path());
        {
            let _lock = first.lock().unwrap();
            let (file, _) = second.root.open_lock_file("store.lock", 0o600).unwrap();
            let contender = noko_flock::LockFile::from_file(file);
            assert!(!contender.try_lock(noko_flock::LockMode::Exclusive).unwrap());
            first.create("journals/example", b"shared").unwrap();
        }
        assert_eq!(second.read("journals/example", 6).unwrap(), b"shared");
        assert!(first.require_repository(&c).is_err());
        fs::rename(&common, base.join("old-common")).unwrap();
        fs::create_dir(&common).unwrap();
        assert!(first.require_current().is_err());
        assert!(root.store(&a, &[]).is_err());
    }

    #[test]
    fn detects_private_subdirectory_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let common = base.join("common");
        fs::create_dir_all(common.join("objects")).unwrap();
        let repo = worktree(&base, "a", &common);
        let root = GitStateRoot::open(&base.join("state"), &[]).unwrap();
        let store = root.store(&repo, &[]).unwrap();
        fs::rename(
            store.path().join("journals"),
            store.path().join("old-journals"),
        )
        .unwrap();
        fs::create_dir(store.path().join("journals")).unwrap();
        assert!(store.create("journals/example", b"x").is_err());
    }

    #[test]
    fn detects_store_and_lock_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let common = base.join("common");
        fs::create_dir_all(common.join("objects")).unwrap();
        let repo = worktree(&base, "a", &common);
        let root = GitStateRoot::open(&base.join("state"), &[]).unwrap();
        let store = root.store(&repo, &[]).unwrap();
        fs::rename(
            store.path().join("store.lock"),
            store.path().join("old-lock"),
        )
        .unwrap();
        fs::write(store.path().join("store.lock"), b"").unwrap();
        assert!(store.lock().is_err());
        assert!(store.read("binding", 4096).is_err());
    }
    #[test]
    fn graft_record_reopen_and_drift_fail_closed() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let common = base.join("common");
        fs::create_dir_all(common.join("objects")).unwrap();
        let repo = worktree(&base, "a", &common);
        let root = GitStateRoot::open(&base.join("state"), &[]).unwrap();
        let store = root.store(&repo, &[]).unwrap();
        let path = store.path().join("empty-grafts");
        assert_eq!(fs::metadata(&path).unwrap().len(), 0);
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert!(root.store(&repo, &[]).is_ok());
        fs::write(&path, b"graft").unwrap();
        assert!(store.require_current().is_err());
        assert!(root.store(&repo, &[]).is_err());
        fs::remove_file(&path).unwrap();
        assert!(root.store(&repo, &[]).is_err());
        symlink("binding", &path).unwrap();
        assert!(root.store(&repo, &[]).is_err());
        fs::remove_file(&path).unwrap();
        fs::write(&path, b"").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(store.require_current().is_err());
    }
}
