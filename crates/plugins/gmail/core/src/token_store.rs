//! Crash-recoverable mutation of private Gmail credentials.
//!
//! Cooperating writers must share the same lock and journal. A process with the
//! same user identity can already read or replace credentials in a private
//! directory and is outside this storage threat model.
use std::sync::Arc;

use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Identity, OwnerCheck, Root, SyncMode};
use serde::{Deserialize, Serialize};

const LIMIT: u64 = 1_048_576;

/// Failure to admit or mutate a credential transaction.
#[derive(Debug, thiserror::Error)]
pub enum TokenStoreError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Lock(#[from] noko_flock::FlockError),
    #[error("invalid token journal")]
    InvalidJournal,
}

#[derive(Serialize, Deserialize)]
struct Journal {
    replace: bool,
    phase: u8,
    dev: u64,
    ino: u64,
    new_dev: Option<u64>,
    new_ino: Option<u64>,
}

/// A pinned token directory and a separately pinned private lock directory.
pub struct TokenStore {
    root: Root,
    locks: Root,
    leaf: String,
    hooks: Option<Arc<dyn FaultHooks>>,
}

impl TokenStore {
    /// Create a store from already pinned private directories and a single token leaf.
    pub fn new(
        root: Root,
        locks: Root,
        leaf: &str,
        hooks: Option<Arc<dyn FaultHooks>>,
    ) -> Result<Self, TokenStoreError> {
        if !noko_fsafe::valid_component(leaf.as_bytes()) || leaf.len() > 150 {
            return Err(FsafeError::InvalidPath.into());
        }
        for dir in [&root, &locks] {
            let info = dir.stat_at("")?.info;
            noko_fsafe::check_owner_policy(
                &info,
                &OwnerCheck {
                    want_dir: true,
                    require_single_link: false,
                    allowed_perm: Some(0o700),
                },
                noko_fsafe::current_euid(),
            )?;
            if dir.has_extended_acl()? {
                return Err(FsafeError::PermissiveMode.into());
            }
        }
        Ok(Self {
            root,
            locks,
            leaf: leaf.to_owned(),
            hooks,
        })
    }

    /// Verify that a credential path names this store's pinned directory and leaf.
    pub fn matches_path(&self, path: &std::path::Path) -> Result<bool, TokenStoreError> {
        let Some(parent) = path.parent() else {
            return Ok(false);
        };
        if path.file_name() != Some(std::ffi::OsStr::new(&self.leaf)) {
            return Ok(false);
        }
        let current = Root::open(parent, true, None)?;
        Ok(current.identity() == self.root.identity())
    }
    fn name(&self, suffix: &str) -> String {
        format!(".{}.{}", self.leaf, suffix)
    }
    fn hook(&self, point: FaultPoint) -> Result<(), TokenStoreError> {
        if let Some(hooks) = &self.hooks {
            hooks.at(point, &self.leaf)?;
        }
        Ok(())
    }
    fn lock(&self) -> Result<noko_flock::LockFile, TokenStoreError> {
        let name = self.name("lock");
        let (file, opened) = self.locks.open_lock_file(&name, 0o600)?;
        let checked = self.locks.stat_regular_without_acl(&name)?;
        noko_fsafe::check_owner_policy(
            &opened,
            &OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            },
            noko_fsafe::current_euid(),
        )?;
        if opened.mode & 0o777 != 0o600 || opened.identity != checked.identity {
            return Err(FsafeError::IdentityChanged.into());
        }
        let lock = noko_flock::LockFile::from_file(file);
        lock.lock(noko_flock::LockMode::Exclusive)?;
        if self.locks.stat_regular_without_acl(&name)?.identity != opened.identity {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(lock)
    }
    fn record(&self, journal: &Journal) -> Result<(), TokenStoreError> {
        let bytes = serde_json::to_vec(journal).map_err(|_| TokenStoreError::InvalidJournal)?;
        self.root
            .write_atomic_without_acl(&self.name("journal"), &bytes, 0o600)?;
        Ok(())
    }
    fn read_optional(
        &self,
        name: &str,
        limit: u64,
    ) -> Result<Option<(Vec<u8>, Identity)>, TokenStoreError> {
        match self.root.read_private_with_identity(name, limit) {
            Ok(value) => Ok(Some(value)),
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                Ok(None)
            }
            Err(error) => Err(error.into()),
        }
    }
    fn remove_optional(&self, name: &str) -> Result<(), TokenStoreError> {
        if self.read_optional(name, LIMIT)?.is_some() {
            self.root.remove_file(name)?;
        }
        Ok(())
    }
    fn recover_locked(&self) -> Result<(), TokenStoreError> {
        let journal_name = self.name("journal");
        let Some((bytes, _)) = self.read_optional(&journal_name, 4096)? else {
            return Ok(());
        };
        let journal: Journal =
            serde_json::from_slice(&bytes).map_err(|_| TokenStoreError::InvalidJournal)?;
        if journal.phase > 3
            || (journal.new_dev.is_some() != journal.new_ino.is_some())
            || (journal.replace && journal.phase >= 1 && journal.new_dev.is_none())
            || (!journal.replace && journal.new_dev.is_some())
        {
            return Err(TokenStoreError::InvalidJournal);
        }
        let old = Identity {
            dev: journal.dev,
            ino: journal.ino,
        };
        let new = journal
            .new_dev
            .zip(journal.new_ino)
            .map(|(dev, ino)| Identity { dev, ino });
        let quarantine = self.name("old");
        let stage = self.name("new");
        let current = self.read_optional(&self.leaf, LIMIT)?.map(|(_, id)| id);
        let quarantined = self.read_optional(&quarantine, LIMIT)?.map(|(_, id)| id);
        if quarantined.is_some_and(|id| id != old) {
            return Err(FsafeError::IdentityChanged.into());
        }
        let staged = self.read_optional(&stage, LIMIT)?.map(|(_, id)| id);
        if journal.phase >= 1 && staged.is_some() && staged != new {
            return Err(FsafeError::IdentityChanged.into());
        }
        match (current, quarantined) {
            (Some(id), None) if id == old => (),
            (None, Some(_)) if journal.phase < 2 => {
                self.root.rename_exclusive(&quarantine, &self.leaf)?;
            }
            (None, Some(_)) if journal.phase >= 2 && journal.replace && staged == new => {
                self.root.rename_exclusive(&stage, &self.leaf)?;
                self.root.remove_file(&quarantine)?;
            }
            (None, Some(_)) if journal.phase >= 2 && !journal.replace => {
                self.root.remove_file(&quarantine)?;
            }
            (Some(id), Some(_)) if Some(id) == new && journal.replace => {
                self.root.remove_file(&quarantine)?;
            }
            // A writer using the shared SDK lock may have installed a fresh
            // private credential after an interrupted transaction. Preserve it
            // rather than leaving recovery permanently blocked by its identity.
            (Some(id), Some(_)) if id != old && Some(id) != new => {
                self.root.remove_file(&quarantine)?;
            }
            (Some(id), None) if Some(id) == new && journal.replace => (),
            (None, None) if !journal.replace && journal.phase >= 2 => (),
            _ => return Err(FsafeError::IdentityChanged.into()),
        }
        self.remove_optional(&stage)?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        self.root.remove_file(&journal_name)?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        Ok(())
    }
    /// Recover any interrupted operation; repeated recovery is safe.
    pub fn recover(&self) -> Result<(), TokenStoreError> {
        let _lock = self.lock()?;
        self.recover_locked()
    }
    /// Read a credential after recovery, retaining its identity for a later mutation.
    pub fn read(&self) -> Result<(Vec<u8>, Identity), TokenStoreError> {
        let _lock = self.lock()?;
        self.recover_locked()?;
        Ok(self.root.read_private_with_identity(&self.leaf, LIMIT)?)
    }
    /// Replace or revoke the credential only if it still has the expected identity.
    pub fn mutate(
        &self,
        expected: Identity,
        replacement: Option<&[u8]>,
    ) -> Result<(), TokenStoreError> {
        let _lock = self.lock()?;
        self.recover_locked()?;
        if replacement.is_some_and(|data| data.len() as u64 > LIMIT) {
            return Err(FsafeError::TooLarge.into());
        }
        let mut journal = Journal {
            replace: replacement.is_some(),
            phase: 0,
            dev: expected.dev,
            ino: expected.ino,
            new_dev: None,
            new_ino: None,
        };
        self.record(&journal)?;
        self.hook(FaultPoint::AfterTempWrite)?;
        if let Some(data) = replacement {
            let stage = self.name("new");
            self.root.write_atomic_without_acl(&stage, data, 0o600)?;
            let (_, id) = self.root.read_private_with_identity(&stage, LIMIT)?;
            journal.new_dev = Some(id.dev);
            journal.new_ino = Some(id.ino);
        }
        journal.phase = 1;
        self.record(&journal)?;
        self.hook(FaultPoint::BeforeRename)?;
        if let Err(error) =
            self.root
                .quarantine_if_identity(&self.leaf, &self.name("old"), expected)
        {
            // A restored mismatch has no quarantine entry. Leave the journal intact
            // whenever restoration is uncertain so recovery can fail closed.
            if matches!(error, FsafeError::IdentityChanged)
                && self.read_optional(&self.name("old"), LIMIT)?.is_none()
            {
                self.remove_optional(&self.name("new"))?;
                self.root.remove_file(&self.name("journal"))?;
                self.root.sync_dir(SyncMode::StandardFsync)?;
            }
            return Err(error.into());
        }
        self.root.sync_dir(SyncMode::StandardFsync)?;
        self.hook(FaultPoint::AfterRename)?;
        journal.phase = 2;
        self.record(&journal)?;
        self.hook(FaultPoint::BeforeDirSync)?;
        if replacement.is_some() {
            self.root.rename_exclusive(&self.name("new"), &self.leaf)?;
        }
        self.root.sync_dir(SyncMode::StandardFsync)?;
        self.hook(FaultPoint::BeforeVerification)?;
        self.root.remove_file(&self.name("old"))?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        journal.phase = 3;
        self.record(&journal)?;
        self.hook(FaultPoint::LeafFile)?;
        self.root.remove_file(&self.name("journal"))?;
        self.root.sync_dir(SyncMode::StandardFsync)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::unix::fs::{PermissionsExt, symlink},
        sync::atomic::{AtomicBool, Ordering},
    };

    struct FailOnce {
        point: FaultPoint,
        fired: AtomicBool,
    }
    impl FaultHooks for FailOnce {
        fn at(&self, point: FaultPoint, path: &str) -> Result<(), FsafeError> {
            if point == self.point && !self.fired.swap(true, Ordering::SeqCst) {
                return Err(FsafeError::FaultInjected(point, path.to_owned()));
            }
            Ok(())
        }
    }
    fn fixture(hooks: Option<Arc<dyn FaultHooks>>) -> (tempfile::TempDir, TokenStore) {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::create_dir(dir.path().join("locks")).unwrap();
        std::fs::set_permissions(
            dir.path().join("locks"),
            std::fs::Permissions::from_mode(0o700),
        )
        .unwrap();
        std::fs::write(dir.path().join("token"), b"old").unwrap();
        std::fs::set_permissions(
            dir.path().join("token"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        let root = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let locks = root.open_dir("locks").unwrap();
        (dir, TokenStore::new(root, locks, "token", hooks).unwrap())
    }
    #[tokio::test]
    async fn sdk_lock_refuses_each_interrupted_phase_until_recovered() {
        use noko_google_auth::storage::{FsafePrivateStorage, StorageError};
        use tokio_util::sync::CancellationToken;

        for phase in 0..=3 {
            let (dir, store) = fixture(None);
            let path = dir.path().canonicalize().unwrap().join("token");
            let (_, old) = store.read().unwrap();
            let mut journal = Journal {
                replace: true,
                phase,
                dev: old.dev,
                ino: old.ino,
                new_dev: None,
                new_ino: None,
            };
            if phase >= 1 {
                store
                    .root
                    .write_atomic_without_acl(".token.new", b"new", 0o600)
                    .unwrap();
                let (_, new) = store.read_optional(".token.new", LIMIT).unwrap().unwrap();
                journal.new_dev = Some(new.dev);
                journal.new_ino = Some(new.ino);
            }
            if phase >= 2 {
                std::fs::rename(&path, dir.path().join(".token.old")).unwrap();
            }
            if phase == 3 {
                std::fs::rename(dir.path().join(".token.new"), &path).unwrap();
            }
            store.record(&journal).unwrap();
            let storage = FsafePrivateStorage::default();
            assert!(matches!(
                storage.lock_refresh(&path, CancellationToken::new()).await,
                Err(StorageError::RecoveryRequired)
            ));
            assert!(matches!(
                storage
                    .lock_refresh_with_recovery(&path, CancellationToken::new(), || Ok(()))
                    .await,
                Err(StorageError::RecoveryRequired)
            ));
            let guard = storage
                .lock_refresh_with_recovery(&path, CancellationToken::new(), || {
                    store.recover().map_err(|_| StorageError::RecoveryRequired)
                })
                .await
                .unwrap();
            assert_eq!(
                guard.read().unwrap(),
                if phase < 2 { b"old" } else { b"new" }
            );
            for suffix in ["journal", "new", "old"] {
                assert!(!dir.path().join(format!(".token.{suffix}")).exists());
            }
        }
    }
    #[test]
    fn six_crash_points_recover_idempotently_for_replace_and_revoke() {
        for point in [
            FaultPoint::AfterTempWrite,
            FaultPoint::BeforeRename,
            FaultPoint::AfterRename,
            FaultPoint::BeforeDirSync,
            FaultPoint::BeforeVerification,
            FaultPoint::LeafFile,
        ] {
            for replacement in [None, Some(&b"new"[..])] {
                let hooks = Arc::new(FailOnce {
                    point,
                    fired: AtomicBool::new(false),
                });
                let (dir, store) = fixture(Some(hooks));
                let (_, id) = store.read().unwrap();
                assert!(store.mutate(id, replacement).is_err());
                store.recover().unwrap();
                store.recover().unwrap();
                let result = std::fs::read(dir.path().join("token"));
                let committed = matches!(
                    point,
                    FaultPoint::BeforeDirSync
                        | FaultPoint::BeforeVerification
                        | FaultPoint::LeafFile
                );
                match (committed, replacement) {
                    (false, _) => assert_eq!(result.unwrap(), b"old"),
                    (true, Some(_)) => assert_eq!(result.unwrap(), b"new"),
                    (true, None) => {
                        assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::NotFound)
                    }
                }
                for suffix in ["journal", "new", "old"] {
                    assert!(!dir.path().join(format!(".token.{suffix}")).exists());
                }
            }
        }
    }
    #[test]
    fn phase_zero_removes_partial_stage_and_invalid_journal_preserves_token() {
        let (dir, store) = fixture(None);
        let (_, id) = store.read().unwrap();
        let journal = Journal {
            replace: true,
            phase: 0,
            dev: id.dev,
            ino: id.ino,
            new_dev: None,
            new_ino: None,
        };
        store.record(&journal).unwrap();
        std::fs::write(dir.path().join(".token.new"), b"partial").unwrap();
        std::fs::set_permissions(
            dir.path().join(".token.new"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        store.recover().unwrap();
        assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"old");
        assert!(!dir.path().join(".token.new").exists());
        assert!(!dir.path().join(".token.journal").exists());
        for bytes in [
            b"invalid".as_slice(),
            br#"{"replace":false,"phase":4,"dev":1,"ino":1,"new_dev":null,"new_ino":null}"#
                .as_slice(),
        ] {
            std::fs::write(dir.path().join(".token.journal"), bytes).unwrap();
            std::fs::set_permissions(
                dir.path().join(".token.journal"),
                std::fs::Permissions::from_mode(0o600),
            )
            .unwrap();
            assert!(matches!(
                store.recover(),
                Err(TokenStoreError::InvalidJournal)
            ));
            assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"old");
        }
    }
    #[test]
    fn recovery_preserves_a_later_private_credential_after_quarantine() {
        for phase in [0, 1, 2, 3] {
            let (dir, store) = fixture(None);
            let (_, id) = store.read().unwrap();
            let journal = Journal {
                replace: false,
                phase,
                dev: id.dev,
                ino: id.ino,
                new_dev: None,
                new_ino: None,
            };
            store.record(&journal).unwrap();
            std::fs::rename(dir.path().join("token"), dir.path().join(".token.old")).unwrap();
            std::fs::write(dir.path().join("token"), b"later").unwrap();
            std::fs::set_permissions(
                dir.path().join("token"),
                std::fs::Permissions::from_mode(0o600),
            )
            .unwrap();
            store.recover().unwrap();
            store.recover().unwrap();
            assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"later");
            for suffix in ["journal", "new", "old"] {
                assert!(!dir.path().join(format!(".token.{suffix}")).exists());
            }
        }
    }
    #[test]
    fn rejects_insecure_lock_files() {
        for link in [false, true] {
            let (dir, store) = fixture(None);
            let lock = dir.path().join("locks/.token.lock");
            if link {
                symlink("../token", &lock).unwrap();
            } else {
                std::fs::write(&lock, b"").unwrap();
                std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o644)).unwrap();
            }
            assert!(store.read().is_err());
        }
    }
    #[test]
    fn mismatch_preserves_replacement() {
        let (dir, store) = fixture(None);
        let (_, id) = store.read().unwrap();
        std::fs::rename(dir.path().join("token"), dir.path().join("original")).unwrap();
        std::fs::write(dir.path().join("token"), b"other").unwrap();
        std::fs::set_permissions(
            dir.path().join("token"),
            std::fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        assert!(store.mutate(id, Some(b"new")).is_err());
        assert_eq!(std::fs::read(dir.path().join("token")).unwrap(), b"other");
        assert_eq!(std::fs::read(dir.path().join("original")).unwrap(), b"old");
        for suffix in ["journal", "new", "old"] {
            assert!(!dir.path().join(format!(".token.{suffix}")).exists());
        }
        assert_eq!(store.read().unwrap().0, b"other");
    }
}
