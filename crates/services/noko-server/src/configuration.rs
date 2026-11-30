//! Host-owned, serialized configuration storage.
//!
//! The directory is selected by the trusted host, never by a GraphQL request.
mod instance_events;
pub mod provider;
mod workflow_paths;

pub use instance_events::{
    EventBinding, EventInputMapping, EventInputMappingMode, EventRegistration, EventSource,
    InstanceEventSnapshot, InstanceInventory,
};
pub use workflow_paths::{WorkflowPathPolicy, WorkflowPathsSnapshot};

use noko_flock::{LockFile, LockMode};
use noko_fsafe::{FsafeError, OwnerCheck, Root, SyncMode, check_owner_policy, current_euid};
use serde::{Serialize, de::DeserializeOwned};
use std::{
    io,
    path::{Path, PathBuf},
};
use workflow_paths::ProvisionedDirectories;

const FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};
const DIRECTORY: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};
const LIMIT: u64 = 4 * 1024 * 1024;
const DATA: &str = "configuration.json";
const LOCK: &str = "configuration.lock";

/// A storage error deliberately omits paths and underlying data.
#[derive(Debug, thiserror::Error)]
#[error("configuration storage unavailable")]
pub struct StoreError;

/// A host-selected directory containing the configuration and its lock.
pub struct ConfigurationStore {
    path: PathBuf,
}

impl ConfigurationStore {
    /// Construct a store for an existing private, trusted directory.
    pub fn open(path: &Path) -> Result<Self, StoreError> {
        if !path.is_absolute()
            || path == Path::new("/")
            || path
                .components()
                .any(|p| matches!(p, std::path::Component::ParentDir))
        {
            return Err(StoreError);
        }
        let store = Self {
            path: path.to_owned(),
        };
        store.root()?;
        Ok(store)
    }

    fn root(&self) -> Result<Root, StoreError> {
        let root = Root::open(&self.path, true, None).map_err(|_| StoreError)?;
        let info = root.stat_at("").map_err(|_| StoreError)?.info;
        check_owner_policy(&info, &DIRECTORY, current_euid()).map_err(|_| StoreError)?;
        Ok(root)
    }

    /// Read a bounded snapshot without publishing or changing the data file.
    pub fn snapshot<T: DeserializeOwned>(&self) -> Result<Option<T>, StoreError> {
        let root = self.root()?;
        let (file, info) = root.open_lock_file(LOCK, 0o600).map_err(|_| StoreError)?;
        check_owner_policy(&info, &FILE, current_euid()).map_err(|_| StoreError)?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive).map_err(|_| StoreError)?;
        self.check_identities::<()>(&root, info.identity)
            .map_err(|_| StoreError)?;
        let current = read_bytes(&root)?
            .as_deref()
            .map(serde_json::from_slice)
            .transpose()
            .map_err(|_| StoreError)?;
        self.check_identities::<()>(&root, info.identity)
            .map_err(|_| StoreError)?;
        Ok(current)
    }

    /// Read, compare and publish under a single interprocess lock. The callback
    /// receives the current stored state (or `None` on first use); its error
    /// aborts publication. Callers must validate and bound their state.
    pub fn change<T, E, R>(
        &self,
        change: impl FnOnce(Option<T>) -> Result<(T, R), E>,
    ) -> Result<R, TransactionError<E>>
    where
        T: Serialize + DeserializeOwned,
    {
        self.change_with_directories(|current| {
            change(current).map(|(next, result)| (next, result, None))
        })
    }

    fn change_with_directories<T, E, R>(
        &self,
        change: impl FnOnce(Option<T>) -> Result<(T, R, Option<ProvisionedDirectories>), E>,
    ) -> Result<R, TransactionError<E>>
    where
        T: Serialize + DeserializeOwned,
    {
        let root = self.root().map_err(|_| TransactionError::Storage)?;
        let (file, info) = root
            .open_lock_file(LOCK, 0o600)
            .map_err(|_| TransactionError::Storage)?;
        check_owner_policy(&info, &FILE, current_euid()).map_err(|_| TransactionError::Storage)?;
        let lock = LockFile::from_file(file);
        lock.lock(LockMode::Exclusive)
            .map_err(|_| TransactionError::Storage)?;
        self.check_identities(&root, info.identity)?;
        let current = read_bytes(&root)
            .map_err(|_| TransactionError::Storage)?
            .as_deref()
            .map(serde_json::from_slice)
            .transpose()
            .map_err(|_| TransactionError::Storage)?;
        let (next, result, directories) = change(current).map_err(TransactionError::Rejected)?;
        let bytes = serde_json::to_vec(&next).map_err(|_| TransactionError::Storage)?;
        if bytes.len() as u64 > LIMIT {
            return Err(TransactionError::Storage);
        }
        self.check_identities(&root, info.identity)?;
        if let Some(pending) = &directories {
            pending.verify().map_err(|_| TransactionError::Storage)?;
        }
        if root.write_atomic(DATA, &bytes, 0o600).is_err() {
            // A late atomic-write error can occur after publication. Retry the
            // directory sync only when the exact new generation is visible.
            if directories.is_none()
                || !read_bytes(&root)
                    .as_ref()
                    .is_ok_and(|value| value.as_deref() == Some(&bytes))
                || root.sync_dir(SyncMode::StandardFsync).is_err()
            {
                return Err(TransactionError::Storage);
            }
        }
        Ok(result)
    }

    fn check_identities<E>(
        &self,
        root: &Root,
        identity: noko_fsafe::Identity,
    ) -> Result<(), TransactionError<E>> {
        if self
            .root()
            .map_err(|_| TransactionError::Storage)?
            .identity()
            != root.identity()
        {
            return Err(TransactionError::Storage);
        }
        let info = root
            .stat_at(LOCK)
            .map_err(|_| TransactionError::Storage)?
            .info;
        check_owner_policy(&info, &FILE, current_euid()).map_err(|_| TransactionError::Storage)?;
        if info.identity != identity {
            return Err(TransactionError::Storage);
        }
        Ok(())
    }
}

/// Distinguishes host validation rejection from a storage failure.
#[derive(Debug)]
pub enum TransactionError<E> {
    Storage,
    Rejected(E),
}

fn read_bytes(root: &Root) -> Result<Option<Vec<u8>>, StoreError> {
    match root.read_file_checked(DATA, LIMIT, &FILE) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(StoreError),
    }
}
