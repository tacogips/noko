//! Guarded package-store reads and transaction orchestration.

mod operations;
mod recovery;
mod staging;

pub use crate::pkgtxn::DbSyncIntent;

/// Kind of package-store mutation being prepared for database synchronization.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DbSyncOperation {
    Install { overwrite: bool },
    Update,
    Remove,
}

/// Verified staged package tree ready to be materialized into SQLite during `Preparing`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PreparedSyncPackage {
    pub name: String,
    pub version: Option<String>,
    /// Relative path to the verified staged package directory under `guard.root()` (`packages/`).
    pub staged_relative_path: String,
    /// Absolute canonical path to the verified staged package directory.
    pub staged_root_path: PathBuf,
    pub before_digest: Option<String>,
    pub after_digest: String,
}

/// Verified proposed package-store mutation passed to [`PackageDbSyncHook::prepare_intent`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DbSyncPrepareContext {
    pub transaction_id: String,
    pub operation: DbSyncOperation,
    pub canonical_store_root: PathBuf,
    pub before_lock_digest: Option<String>,
    pub after_lock_digest: String,
    pub staged_packages: Vec<PreparedSyncPackage>,
    pub removed_packages: Vec<String>,
}

/// Database synchronization operations invoked while the package store is exclusively guarded.
pub trait PackageDbSyncHook {
    fn prepare_intent(
        &self,
        guard: &StoreGuard,
        context: &DbSyncPrepareContext,
    ) -> Result<Option<DbSyncIntent>, String>;
    fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String>;
    fn on_roll_forward(&self, intent: &DbSyncIntent) -> Result<(), String>;
    fn on_roll_back(&self, intent: &DbSyncIntent) -> Result<(), String>;
    fn on_clean_store_startup(&self, canonical_store_root: &Path) -> Result<(), String>;
}

pub use operations::{
    InstallSource, LockMigration, MigratedEntry, OperationOptions, OperationResult, PackageStore,
    ReplayRequests, SkippedEntry,
};
pub use staging::{
    StageInput, StageMode, StageOptions, StagedBatch, StagedPackage, StagedSkill, stage_upserts,
    stage_upserts_with_lock_root,
};

use std::{
    io::{self, Read},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

use crate::{
    checked_file::CheckedFile,
    install_plan::{self, Candidate, InstallPlan, PlanError},
    lockfile::{LOCK_LIMIT, LOCKFILE_NAMES, LockFile, LockfileError},
    store_lock::{StoreGuard, StoreLockError},
};
use noko_fsafe::{FileKind, FsafeError, Root, StatInfo};

const JOURNAL: &str = ".pkg-txn.json";

/// A scope whose `packages` directory and lockfile share one pinned parent.
#[derive(Debug, Clone)]
pub struct StoreConfig {
    scope_root: PathBuf,
    lockfile_root: PathBuf,
}

impl StoreConfig {
    #[must_use]
    pub fn new(scope_root: PathBuf) -> Self {
        Self {
            lockfile_root: scope_root.clone(),
            scope_root,
        }
    }
    /// Configure a separate directory for the portable administrative lockfile.
    #[must_use]
    pub fn with_lockfile_root(scope_root: PathBuf, lockfile_root: PathBuf) -> Self {
        Self {
            scope_root,
            lockfile_root,
        }
    }
    #[must_use]
    pub fn lockfile_root(&self) -> &Path {
        &self.lockfile_root
    }
    #[must_use]
    pub fn scope_root(&self) -> &Path {
        &self.scope_root
    }

    fn open(&self) -> Result<(Root, Root, Root), StoreError> {
        let scope = Root::open(&self.scope_root, true, None)?;
        let packages = scope.open_dir("packages")?;
        if !scope.names_at("")?.iter().any(|name| name == "packages")
            || scope.stat_at("packages")?.info.identity != packages.identity()
        {
            return Err(StoreError::Changed);
        }
        let lockfile = Root::open(&self.lockfile_root, true, None)?;
        Ok((scope, packages, lockfile))
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
    #[error(transparent)]
    Lock(#[from] StoreLockError),
    #[error(transparent)]
    Lockfile(#[from] LockfileError),
    #[error(transparent)]
    Plan(#[from] PlanError),
    #[error(transparent)]
    Inspection(#[from] crate::integrity::IntegrityError),
    #[error(transparent)]
    Scanner(#[from] crate::scanner::CheckError),
    #[error(transparent)]
    Skill(#[from] crate::skills::SkillError),
    #[error(transparent)]
    Installed(#[from] crate::installed::InstalledError),
    #[error("package operation failed ({operation}) and stage cleanup failed ({cleanup})")]
    Cleanup {
        operation: Box<StoreError>,
        cleanup: Box<StoreError>,
    },
    #[error("ambiguous package transaction")]
    AmbiguousPackageTransaction,
    #[error("package transaction failed: {0}")]
    Transaction(String),
    #[error("installed package already exists: {0}")]
    AlreadyInstalled(String),
    #[error("installed package not found: {0}")]
    NotInstalled(String),
    #[error(
        "installed dependency is missing or does not match the lock: {0} \
         (repair it with `noko package install {0} --overwrite`, adding --scope user for the user scope)"
    )]
    DependencyMismatch(String),
    #[error("pending package transaction")]
    PendingPackageTransaction,
    #[error("package store changed during operation")]
    Changed,
    #[error("invalid or missing trusted lockfile")]
    InvalidLock,
}

/// The exact selected administrative lock bytes and the canonical preimage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LockSnapshot {
    pub selected_name: Option<&'static str>,
    pub selected_bytes: Option<Vec<u8>>,
    pub canonical_bytes: Option<Vec<u8>>,
    root_identity: noko_fsafe::Identity,
    selected_evidence: Option<LeafEvidence>,
    canonical_evidence: Option<LeafEvidence>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct LeafEvidence {
    stat: StatInfo,
    change_time: (i64, i64),
    bytes: Vec<u8>,
}

impl LockSnapshot {
    pub fn decoded_or_default(&self) -> Result<LockFile, StoreError> {
        self.selected_bytes
            .as_deref()
            .map(LockFile::decode)
            .transpose()
            .map(|v| v.unwrap_or_default())
            .map_err(Into::into)
    }
    pub fn replay_requests(&self) -> Result<Vec<crate::lockfile::LockEntry>, StoreError> {
        Ok(install_plan::replay_requests(
            self.selected_bytes
                .as_deref()
                .ok_or(StoreError::InvalidLock)?,
        )?)
    }
    pub fn plan_ci(&self, candidates: &[Candidate<'_>]) -> Result<InstallPlan, StoreError> {
        Ok(install_plan::plan_ci(
            self.selected_bytes
                .as_deref()
                .ok_or(StoreError::InvalidLock)?,
            candidates,
        )?)
    }
    pub fn plan_upsert(&self, candidates: &[Candidate<'_>]) -> Result<InstallPlan, StoreError> {
        Ok(install_plan::plan_upsert(
            &self.decoded_or_default()?,
            candidates,
        )?)
    }
    fn plan_upsert_retaining(
        &self,
        candidates: &[Candidate<'_>],
        retained_registries: &std::collections::BTreeMap<String, String>,
    ) -> Result<InstallPlan, StoreError> {
        Ok(install_plan::plan_upsert_retaining(
            &self.decoded_or_default()?,
            candidates,
            retained_registries,
        )?)
    }
    pub fn plan_remove(&self, package: &str) -> Result<InstallPlan, StoreError> {
        Ok(install_plan::plan_remove(
            &self.decoded_or_default()?,
            package,
        )?)
    }
}

fn missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == io::ErrorKind::NotFound)
}

fn leaf(root: &Root, name: &str) -> Result<Option<LeafEvidence>, StoreError> {
    let names = root.names_at("")?;
    if !names.iter().any(|entry| entry == name) {
        if names.iter().any(|entry| entry.eq_ignore_ascii_case(name)) {
            return Err(StoreError::InvalidLock);
        }
        return match root.stat_at(name) {
            Err(error) if missing(&error) => Ok(None),
            Ok(_) => Err(StoreError::InvalidLock),
            Err(error) => Err(error.into()),
        };
    }
    let stat = match root.stat_at(name) {
        Ok(stat) => stat,
        Err(error) if missing(&error) => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    if stat.info.kind != FileKind::Regular
        || stat.info.nlink != 1
        || stat.info.mode & 0o022 != 0
        || stat.info.size > LOCK_LIMIT
    {
        return Err(StoreError::InvalidLock);
    }
    let mut file = CheckedFile::open(root, name, stat)?;
    let metadata = file.file.metadata().map_err(|source| FsafeError::Io {
        op: "inspect lockfile",
        path: name.into(),
        source,
    })?;
    let change_time = (metadata.ctime(), metadata.ctime_nsec());
    let mut bytes = Vec::with_capacity(stat.info.size as usize);
    (&mut file.file)
        .take(LOCK_LIMIT + 1)
        .read_to_end(&mut bytes)
        .map_err(|source| FsafeError::Io {
            op: "read lockfile",
            path: name.into(),
            source,
        })?;
    file.verify(root, name)?;
    if bytes.len() as u64 != stat.info.size {
        return Err(StoreError::Changed);
    }
    Ok(Some(LeafEvidence {
        stat,
        change_time,
        bytes,
    }))
}

fn snapshot(scope: &Root) -> Result<LockSnapshot, StoreError> {
    let canonical = leaf(scope, LOCKFILE_NAMES[0])?;
    let (selected_name, selected_evidence) = match &canonical {
        Some(evidence) => (Some(LOCKFILE_NAMES[0]), Some(evidence.clone())),
        None => match leaf(scope, LOCKFILE_NAMES[1])? {
            Some(evidence) => (Some(LOCKFILE_NAMES[1]), Some(evidence)),
            None => (None, None),
        },
    };
    Ok(LockSnapshot {
        root_identity: scope.identity(),
        selected_name,
        selected_bytes: selected_evidence.as_ref().map(|value| value.bytes.clone()),
        canonical_bytes: canonical.as_ref().map(|value| value.bytes.clone()),
        selected_evidence,
        canonical_evidence: canonical,
    })
}

fn journal_pending(guard: &StoreGuard) -> Result<bool, StoreError> {
    guard.require_current_lock()?;
    match guard.root().stat_at(JOURNAL) {
        Ok(_) => Ok(true),
        Err(error) if missing(&error) => Ok(false),
        Err(error) => Err(error.into()),
    }
}

// Writers also need to discover unpublished preparation before starting work.
fn pending(guard: &StoreGuard) -> Result<bool, StoreError> {
    if journal_pending(guard)? {
        return Ok(true);
    }
    Ok(guard.root().names_at("")?.iter().any(|name| {
        let lower = name.to_ascii_lowercase();
        lower == JOURNAL
            || lower.starts_with(".pkg-txn-prepared-")
            || lower.starts_with(".pkg-txn-stage-")
    }))
}

fn require_scope(
    config: &StoreConfig,
    scope: &Root,
    lockfile: &Root,
    guard: &StoreGuard,
) -> Result<(), StoreError> {
    guard.require_current_lock()?;
    let (current, packages, current_lockfile) = config.open()?;
    if current.identity() != scope.identity()
        || packages.identity() != guard.root().identity()
        || current_lockfile.identity() != lockfile.identity()
    {
        return Err(StoreError::Changed);
    }
    Ok(())
}

/// Run a consistent callback while holding Shared. Read-only mode never creates a lock.
/// Writable recovery is supplied by the transaction coordinator and runs under Exclusive.
pub fn read_consistent<T>(
    config: &StoreConfig,
    writable: bool,
    mut recover: impl FnMut(&Root, &StoreGuard) -> Result<(), StoreError>,
    callback: impl FnOnce(&Root, &StoreGuard, &LockSnapshot) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    read_consistent_pinned(
        config,
        writable,
        |scope, _, guard| recover(scope, guard),
        |scope, _, guard, snapshot| callback(scope, guard, snapshot),
    )
}

/// Run recovery and the read callback with both pinned roots exposed.
pub fn read_consistent_pinned<T>(
    config: &StoreConfig,
    writable: bool,
    mut recover: impl FnMut(&Root, &Root, &StoreGuard) -> Result<(), StoreError>,
    callback: impl FnOnce(&Root, &Root, &StoreGuard, &LockSnapshot) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let (mut scope, packages, mut lockfile) = config.open()?;
    let scope_identity = scope.identity();
    let package_identity = packages.identity();
    let lockfile_identity = lockfile.identity();
    let mut guard = StoreGuard::shared(packages)?;
    require_scope(config, &scope, &lockfile, &guard)?;
    if journal_pending(&guard)? {
        if !writable {
            return Err(StoreError::PendingPackageTransaction);
        }
        let lock_identity = guard.lock_identity();
        drop(guard);
        drop(scope);
        drop(lockfile);
        let (exclusive_scope, packages, exclusive_lockfile) = config.open()?;
        if exclusive_scope.identity() != scope_identity
            || packages.identity() != package_identity
            || exclusive_lockfile.identity() != lockfile_identity
        {
            return Err(StoreError::Changed);
        }
        let exclusive = StoreGuard::exclusive_existing(packages)?;
        if exclusive.lock_identity() != lock_identity {
            return Err(StoreError::Changed);
        }
        require_scope(config, &exclusive_scope, &exclusive_lockfile, &exclusive)?;
        if journal_pending(&exclusive)? {
            recover(&exclusive_scope, &exclusive_lockfile, &exclusive)?;
        }
        if journal_pending(&exclusive)? {
            return Err(StoreError::PendingPackageTransaction);
        }
        drop(exclusive);
        drop(exclusive_scope);
        drop(exclusive_lockfile);
        let (new_scope, packages, new_lockfile) = config.open()?;
        if new_scope.identity() != scope_identity
            || packages.identity() != package_identity
            || new_lockfile.identity() != lockfile_identity
        {
            return Err(StoreError::Changed);
        }
        scope = new_scope;
        lockfile = new_lockfile;
        guard = StoreGuard::shared(packages)?;
        if guard.lock_identity() != lock_identity {
            return Err(StoreError::Changed);
        }
        require_scope(config, &scope, &lockfile, &guard)?;
        if journal_pending(&guard)? {
            return Err(StoreError::PendingPackageTransaction);
        }
    }
    let before = snapshot(&lockfile)?;
    let result = callback(&scope, &lockfile, &guard, &before)?;
    require_scope(config, &scope, &lockfile, &guard)?;
    if journal_pending(&guard)? || snapshot(&lockfile)? != before {
        return Err(StoreError::Changed);
    }
    Ok(result)
}

/// Run preparation under the same Exclusive guard; recovery must finish first.
/// The callback must not mutate live targets or publish a lock outside the journal engine.
pub fn prepare_exclusive<T>(
    config: &StoreConfig,
    mut recover: impl FnMut(&Root, &StoreGuard) -> Result<(), StoreError>,
    callback: impl FnOnce(&Root, &StoreGuard, &LockSnapshot) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    prepare_exclusive_pinned(
        config,
        |scope, _, guard| recover(scope, guard),
        |scope, _, guard, snapshot| callback(scope, guard, snapshot),
    )
}

/// Run preparation and recovery with both pinned roots exposed under Exclusive.
pub fn prepare_exclusive_pinned<T>(
    config: &StoreConfig,
    mut recover: impl FnMut(&Root, &Root, &StoreGuard) -> Result<(), StoreError>,
    callback: impl FnOnce(&Root, &Root, &StoreGuard, &LockSnapshot) -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let (scope, packages, lockfile) = config.open()?;
    let guard = StoreGuard::exclusive(packages)?;
    require_scope(config, &scope, &lockfile, &guard)?;
    if pending(&guard)? {
        recover(&scope, &lockfile, &guard)?;
    }
    if pending(&guard)? {
        return Err(StoreError::PendingPackageTransaction);
    }
    let before = snapshot(&lockfile)?;
    let result = callback(&scope, &lockfile, &guard, &before)?;
    require_scope(config, &scope, &lockfile, &guard)?;
    if pending(&guard)? || snapshot(&lockfile)? != before {
        return Err(StoreError::Changed);
    }
    Ok(result)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn fixture() -> (tempfile::TempDir, StoreConfig) {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join("packages")).unwrap();
        let config = StoreConfig::new(dir.path().canonicalize().unwrap());
        (dir, config)
    }

    #[test]
    fn lock_precedence_and_canonical_absence_are_exact() {
        let (dir, config) = fixture();
        let legacy = b"{\"lockfileVersion\":1,\"generatedBy\":\"riela\",\"packages\":{}}\n";
        std::fs::write(dir.path().join("riela-lock.json"), legacy).unwrap();
        prepare_exclusive(
            &config,
            |_, _| unreachable!(),
            |_, _, lock| {
                assert_eq!(lock.selected_name, Some("riela-lock.json"));
                assert_eq!(lock.selected_bytes.as_deref(), Some(legacy.as_slice()));
                assert_eq!(lock.canonical_bytes, None);
                assert_eq!(lock.plan_ci(&[])?.lock_bytes, legacy);
                Ok(())
            },
        )
        .unwrap();
        std::fs::write(dir.path().join("noko-lock.json"), b"bad").unwrap();
        prepare_exclusive(
            &config,
            |_, _| unreachable!(),
            |_, _, lock| {
                assert_eq!(lock.selected_name, Some("noko-lock.json"));
                assert!(lock.decoded_or_default().is_err());
                Ok(())
            },
        )
        .unwrap();
    }

    #[test]
    fn readonly_pending_and_writable_recovery() {
        let (dir, config) = fixture();
        let packages = dir.path().join("packages");
        std::fs::write(packages.join(".packages.lock"), b"").unwrap();
        std::fs::write(packages.join(JOURNAL), b"journal").unwrap();
        let result = read_consistent(&config, false, |_, _| unreachable!(), |_, _, _| Ok(()));
        assert!(matches!(result, Err(StoreError::PendingPackageTransaction)));
        read_consistent(
            &config,
            true,
            |_, guard| {
                guard.require_exclusive()?;
                guard.root().unlink_at(JOURNAL)?;
                Ok(())
            },
            |_, guard, lock| {
                assert!(guard.require_exclusive().is_err());
                assert_eq!(lock.canonical_bytes, None);
                Ok(())
            },
        )
        .unwrap();
    }

    #[test]
    fn readonly_missing_lock_is_never_created() {
        let (dir, config) = fixture();
        assert!(read_consistent(&config, false, |_, _| unreachable!(), |_, _, _| Ok(())).is_err());
        assert!(!dir.path().join("packages/.packages.lock").exists());
    }

    #[test]
    fn reconstructed_plan_rejects_tampered_bytes() {
        let (dir, _) = fixture();
        let scope = Root::open(&dir.path().canonicalize().unwrap(), true, None).unwrap();
        let lock = snapshot(&scope).unwrap();
        let mut plan = lock.plan_upsert(&[]).unwrap();
        let input = StageInput {
            snapshot: &lock,
            plan: &plan,
            candidates: &[],
            sources: &[],
            mode: StageMode::Upsert,
        };
        assert!(staging::validate_plan(&input).is_ok());
        plan.lock_bytes.push(b' ');
        let input = StageInput {
            snapshot: &lock,
            plan: &plan,
            candidates: &[],
            sources: &[],
            mode: StageMode::Upsert,
        };
        assert!(matches!(
            staging::validate_plan(&input),
            Err(StoreError::InvalidLock)
        ));
    }

    #[test]
    fn read_detects_same_bytes_replacement_and_new_canonical_leaf() {
        let (dir, config) = fixture();
        std::fs::write(dir.path().join("packages/.packages.lock"), b"").unwrap();
        let legacy = dir.path().join("riela-lock.json");
        std::fs::write(&legacy, b"same").unwrap();
        let result = read_consistent(
            &config,
            false,
            |_, _| unreachable!(),
            |_, _, _| {
                std::fs::rename(&legacy, dir.path().join("old-lock")).unwrap();
                std::fs::write(&legacy, b"same").unwrap();
                Ok(())
            },
        );
        assert!(matches!(result, Err(StoreError::Changed)));
        let result = read_consistent(
            &config,
            false,
            |_, _| unreachable!(),
            |_, _, _| {
                std::fs::write(dir.path().join("noko-lock.json"), b"same").unwrap();
                Ok(())
            },
        );
        assert!(matches!(result, Err(StoreError::Changed)));
    }
}
