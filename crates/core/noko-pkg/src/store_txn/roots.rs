use super::*;
use crate::lockfile::LOCK_LIMIT;
use crate::pkgtxn::{DirectoryBinding, FlatAuthority, FlockBinding, LockAuthority, LockSelector};
use noko_fsafe::{FsafeError, OwnerCheck, Root};

/// The independently pinned package scope and lockfile parent.
pub(crate) struct TransactionRoots<'a> {
    pub(crate) scope: &'a Root,
    pub(crate) lock: &'a Root,
    pub(crate) selector: LockSelector,
    pub(super) skill_scope: Option<crate::skills::SkillScope<'a>>,
    migration_source: Option<String>,
}

impl<'a> TransactionRoots<'a> {
    pub(crate) fn new(scope: &'a Root, lock: &'a Root, selector: LockSelector) -> Self {
        Self {
            scope,
            lock,
            selector,
            skill_scope: None,
            migration_source: None,
        }
    }
    pub(crate) fn with_skill_scope(mut self, scope: crate::skills::SkillScope<'a>) -> Self {
        self.skill_scope = Some(scope);
        self
    }

    pub(crate) fn with_migration_source(mut self, digest: Option<String>) -> Self {
        self.migration_source = digest;
        self
    }

    pub(crate) fn name(&self) -> &'static str {
        match self.selector {
            LockSelector::Canonical => "noko-lock.json",
            LockSelector::Legacy => "riela-lock.json",
        }
    }
    pub(crate) fn authority(&self) -> Result<LockAuthority, TransactionError> {
        self.lock.require_identity()?;
        let path = self.lock.stable_path()?;
        let root = path.to_str().ok_or(TransactionError::Unsafe)?.to_owned();
        Ok(LockAuthority {
            root,
            selector: self.selector,
            legacy_source_digest: self.migration_source.clone(),
        })
    }
    pub(crate) fn bind_flat_authority(
        &self,
        guard: &StoreGuard,
        record: &mut Record,
        authorized: &HashSet<String>,
    ) -> Result<(), TransactionError> {
        super::flat::prepare_authority(guard, self, record, authorized)?;
        Ok(())
    }

    pub(crate) fn require_flat_roots(
        &self,
        authority: &FlatAuthority,
    ) -> Result<(), TransactionError> {
        if self.skill_scope.is_none()
            || directory_binding(self.scope)? != authority.scope
            || directory_binding(self.lock)? != authority.lock
        {
            return Err(TransactionError::Unsafe);
        }
        Ok(())
    }

    pub(crate) fn require_flat_store(
        &self,
        guard: &StoreGuard,
        authority: &FlatAuthority,
    ) -> Result<(), TransactionError> {
        self.require_flat_roots(authority)?;
        if self.scope.open_dir("packages")?.identity() != guard.root().identity()
            || persistent_lock_binding(guard)? != authority.persistent_lock
        {
            return Err(TransactionError::Unsafe);
        }
        Ok(())
    }

    pub(crate) fn require_selected(&self) -> Result<(), TransactionError> {
        self.scope.require_identity()?;
        self.lock.require_identity()?;
        if self.selector == LockSelector::Legacy && self.read_leaf("noko-lock.json")?.is_some() {
            return Err(TransactionError::Unsafe);
        }
        if let Some(bytes) = self.read_leaf(self.name())? {
            crate::lockfile::LockFile::decode(&bytes).map_err(|_| TransactionError::Unsafe)?;
        }
        Ok(())
    }
    pub(crate) fn validate(&self, record: &Record) -> Result<(), TransactionError> {
        self.require_selected()?;
        if let Some(flat) = &record.flat_authority {
            self.require_flat_roots(flat)?;
        }
        let current = self.authority()?;
        match &record.lock_authority {
            Some(authority)
                if authority.root == current.root && authority.selector == current.selector => {}
            None if self.scope.identity() == self.lock.identity() => (),
            _ => return Err(TransactionError::Unsafe),
        }
        if self.selector == LockSelector::Canonical && record.before_lock_digest.is_none() {
            let claimed = record
                .lock_authority
                .as_ref()
                .and_then(|authority| authority.legacy_source_digest.as_ref());
            let observed = self
                .read_leaf(crate::lockfile::LOCKFILE_NAMES[1])?
                .as_deref()
                .map(crate::pkgtxn::digest);
            if claimed != observed.as_ref() {
                return Err(TransactionError::Unsafe);
            }
        }
        Ok(())
    }
    pub(crate) fn read_selected(
        &self,
        record: &Record,
    ) -> Result<Option<Vec<u8>>, TransactionError> {
        self.validate(record)?;
        self.read_leaf(self.name())
    }
    pub(crate) fn read_leaf(&self, name: &str) -> Result<Option<Vec<u8>>, TransactionError> {
        let names = self.lock.names_at("")?;
        if names
            .iter()
            .any(|entry| entry != name && entry.to_lowercase() == name)
        {
            return Err(TransactionError::Unsafe);
        }
        let stat = match self.lock.stat_at(name) {
            Ok(stat) => stat,
            Err(FsafeError::Io { source, .. }) if source.kind() == io::ErrorKind::NotFound => {
                return Ok(None);
            }
            Err(error) => return Err(error.into()),
        };
        if !names.iter().any(|entry| entry == name) {
            return Err(TransactionError::Unsafe);
        }
        let private_artifact =
            name.starts_with(".noko-lock-stage-") || name.starts_with(".noko-lock-backup-");
        if (private_artifact && stat.info.mode & 0o7777 != 0o600)
            || (!private_artifact && stat.info.mode & 0o022 != 0)
        {
            return Err(TransactionError::Unsafe);
        }
        let policy = OwnerCheck {
            want_dir: false,
            require_single_link: true,
            allowed_perm: Some(stat.info.mode & 0o777),
        };
        match self.lock.read_file_checked(name, LOCK_LIMIT, &policy) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(error) => Err(error.into()),
        }
    }
}

pub(super) fn directory_binding(root: &Root) -> Result<DirectoryBinding, TransactionError> {
    root.require_identity()?;
    let identity = root.identity();
    let path = root.stable_path()?;
    if Root::open(&path, true, None)?.identity() != identity || root.stable_path()? != path {
        return Err(TransactionError::Unsafe);
    }
    Ok(DirectoryBinding {
        path: path.to_str().ok_or(TransactionError::Unsafe)?.into(),
        device: identity.dev,
        inode: identity.ino,
    })
}

pub(super) fn persistent_lock_binding(
    guard: &StoreGuard,
) -> Result<FlockBinding, TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let identity = guard.lock_identity();
    Ok(FlockBinding {
        device: identity.dev,
        inode: identity.ino,
    })
}
