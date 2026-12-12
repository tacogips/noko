//! Public package operations backed by the durable transaction coordinator.

mod dependencies;
mod migration;

pub use migration::{LockMigration, MigratedEntry, SkippedEntry};

use dependencies::{require_installed_dependencies, retained_registries};

use super::{
    LockSnapshot, StageInput, StageMode, StageOptions, StoreConfig, StoreError, missing, pending,
    read_consistent_pinned,
    recovery::{authorize_pending, raw_digest},
    require_scope, snapshot,
    staging::{assembly_checkpoint, stage_owned},
};
use crate::{
    index::package_filesystem_key,
    install_plan::{Candidate, Change, InstallPlan, PlanError},
    installed::admission_receipt_path,
    lockfile::{LockEntry, LockFile},
    materialize::Materialized,
    pkgtxn::{LockAuthority, LockSelector, Phase, Record, Target, TargetKind},
    scanner::{CheckResult, ContainerRequest, Mode},
    skills::SkillScope,
    store_lock::StoreGuard,
    store_txn,
    txn_target_digest::observe_target,
};
use noko_fsafe::{FileKind, FsafeError, Identity, Root, SyncMode};
use std::collections::HashSet;

/// Install or update one verified source with an independent digest expectation.
pub struct InstallSource<'a> {
    pub materialized: &'a Materialized,
    pub expected_digest: &'a str,
    pub branch: Option<&'a str>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct OperationOptions {
    pub overwrite: bool,
    pub scan_mode: Mode,
    pub container: ContainerRequest,
}

#[derive(Debug)]
pub struct OperationResult {
    pub lock: LockFile,
    pub changes: Vec<Change>,
    pub scans: Vec<CheckResult>,
}

/// Acquisition input from a consistent store snapshot. Keep this alongside
/// materializations acquired outside the lock and present both to CI.
pub struct ReplayRequests {
    entries: Vec<LockEntry>,
    lock: LockSnapshot,
    scope_identity: Identity,
    packages_identity: Identity,
    lock_identity: Identity,
    selected: Option<Vec<String>>,
}

impl ReplayRequests {
    #[must_use]
    pub fn entries(&self) -> &[LockEntry] {
        &self.entries
    }

    /// Restrict materialization and replay to one package while retaining the full lock snapshot.
    pub fn select(mut self, name: &str) -> Result<Self, StoreError> {
        if !self.entries.iter().any(|entry| entry.name == name) {
            return Err(StoreError::NotInstalled(name.into()));
        }
        self.entries.retain(|entry| entry.name == name);
        self.selected = Some(vec![name.into()]);
        Ok(self)
    }
    /// Select a package and all transitive dependencies from the same snapshot.
    pub fn select_with_dependencies(mut self, name: &str) -> Result<Self, StoreError> {
        let mut selected = std::collections::BTreeSet::new();
        let mut pending = vec![name.to_owned()];
        while let Some(id) = pending.pop() {
            if !selected.insert(id.clone()) {
                continue;
            }
            let entry = self
                .entries
                .iter()
                .find(|entry| entry.name == id)
                .ok_or_else(|| StoreError::NotInstalled(id.clone()))?;
            pending.extend(entry.dependencies.iter().cloned());
        }
        self.entries.retain(|entry| selected.contains(&entry.name));
        self.selected = Some(selected.into_iter().collect());
        Ok(self)
    }
}

/// A configured package store with independently supplied skill destinations.
pub struct PackageStore<'a> {
    config: StoreConfig,
    skill_scope: SkillScope<'a>,
    db_sync_hook: Option<&'a (dyn crate::PackageDbSyncHook + Sync)>,
}

struct Mutation {
    scope: Root,
    lockfile: Root,
    guard: StoreGuard,
    before: LockSnapshot,
}

impl<'a> PackageStore<'a> {
    #[must_use]
    pub fn new(config: StoreConfig, skill_scope: SkillScope<'a>) -> Self {
        Self {
            config,
            skill_scope,
            db_sync_hook: None,
        }
    }

    /// Configure the database synchronization hook for package mutations and recovery.
    #[must_use]
    pub fn with_db_sync_hook(mut self, hook: &'a (dyn crate::PackageDbSyncHook + Sync)) -> Self {
        self.db_sync_hook = Some(hook);
        self
    }

    /// Read under Shared. Writable reads recover a pending transaction under
    /// Exclusive and reacquire the same shared lock before returning data.
    pub fn read<T>(
        &self,
        writable: bool,
        callback: impl FnOnce(&Root, &Root, &StoreGuard, &LockSnapshot) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        read_consistent_pinned(
            &self.config,
            writable,
            |scope, lockfile, guard| self.recover(scope, lockfile, guard),
            callback,
        )
    }

    /// Plan the upsert that [`Self::update`] would commit, without writing.
    pub fn preview_upsert(&self, candidates: &[Candidate<'_>]) -> Result<InstallPlan, StoreError> {
        self.read(false, |_, _, guard, before| {
            let current = before.decoded_or_default()?;
            require_installed_dependencies(guard, &current, candidates)?;
            let retained = retained_registries(guard, &current, candidates)?;
            before.plan_upsert_retaining(candidates, &retained)
        })
    }

    /// Capture the exact portable lock and its acquisition requests without
    /// holding the store lock during network, archive or other source acquisition.
    pub fn replay_requests(&self, writable: bool) -> Result<ReplayRequests, StoreError> {
        self.read(writable, |scope, _, guard, before| {
            let entries = before.replay_requests()?;
            Ok(ReplayRequests {
                entries,
                lock: before.clone(),
                scope_identity: scope.identity(),
                packages_identity: guard.root().identity(),
                lock_identity: guard.lock_identity(),
                selected: None,
            })
        })
    }

    pub fn install(
        &self,
        sources: &[InstallSource<'_>],
        options: OperationOptions,
        available: impl FnMut(&str) -> bool,
    ) -> Result<OperationResult, StoreError> {
        self.upsert(None, sources, options, available)
    }

    /// Update an existing package, optionally materializing its dependencies.
    pub fn update(
        &self,
        package: &str,
        sources: &[InstallSource<'_>],
        options: OperationOptions,
        available: impl FnMut(&str) -> bool,
    ) -> Result<OperationResult, StoreError> {
        self.upsert(Some(package), sources, options, available)
    }

    fn upsert(
        &self,
        update: Option<&str>,
        sources: &[InstallSource<'_>],
        options: OperationOptions,
        available: impl FnMut(&str) -> bool,
    ) -> Result<OperationResult, StoreError> {
        if sources.is_empty() {
            return Err(PlanError::Invalid("no install sources".into()).into());
        }
        let candidates: Vec<_> = sources
            .iter()
            .map(|source| Candidate {
                inspection: source.materialized.inspection(),
                source: source.materialized.source().clone(),
                registry: source.materialized.registry_id().map(str::to_owned),
                branch: source.branch.map(str::to_owned),
                expected_digest: source.expected_digest,
            })
            .collect();
        let materialized: Vec<_> = sources.iter().map(|source| source.materialized).collect();
        let initialize = update.is_none() && self.needs_initialization()?;
        if initialize {
            self.preflight_initial_install(&candidates, &materialized, options)?;
            self.initialize_layout()?;
        }
        let mutation = self.begin(initialize)?;
        let current = mutation.before.decoded_or_default()?;
        // Authoritative: a caller's earlier look at an installed dependency
        // did not hold this exclusive lock.
        require_installed_dependencies(&mutation.guard, &current, &candidates)?;
        let retained = retained_registries(&mutation.guard, &current, &candidates)?;
        let plan = mutation
            .before
            .plan_upsert_retaining(&candidates, &retained)?;
        if let Some(name) = update {
            if !current.packages.contains_key(name) {
                return Err(StoreError::NotInstalled(name.into()));
            }
            if !plan
                .changes
                .iter()
                .any(|change| matches!(change, Change::Upsert(id) if id == name))
            {
                return Err(PlanError::Invalid(name.into()).into());
            }
        } else if !options.overwrite {
            for change in &plan.changes {
                if let Change::Upsert(name) = change
                    && (current.packages.contains_key(name)
                        || physical_present(&mutation.guard, name)?)
                {
                    return Err(StoreError::AlreadyInstalled(name.clone()));
                }
            }
        }
        let input = StageInput {
            snapshot: &mutation.before,
            plan: &plan,
            candidates: &candidates,
            sources: &materialized,
            mode: StageMode::Upsert,
        };
        let operation = if update.is_some() {
            crate::DbSyncOperation::Update
        } else {
            crate::DbSyncOperation::Install {
                overwrite: options.overwrite,
            }
        };
        let scans = self.commit_upserts(&mutation, &input, options, operation, available)?;
        Ok(outcome(plan, scans))
    }

    /// Replay the captured lock byte-for-byte, including approved legacy input.
    /// Sources must have been acquired before this method takes Exclusive.
    pub fn ci(
        &self,
        request: &ReplayRequests,
        sources: &[&Materialized],
        options: OperationOptions,
        available: impl FnMut(&str) -> bool,
    ) -> Result<OperationResult, StoreError> {
        let mutation = self.begin(false)?;
        if mutation.before != request.lock
            || mutation.scope.identity() != request.scope_identity
            || mutation.guard.root().identity() != request.packages_identity
            || mutation.guard.lock_identity() != request.lock_identity
        {
            return Err(StoreError::Changed);
        }
        let candidates: Vec<_> = sources
            .iter()
            .map(|materialized| Candidate {
                inspection: materialized.inspection(),
                source: materialized.source().clone(),
                registry: materialized.registry_id().map(str::to_owned),
                branch: None,
                // plan_ci overrides this field with the exact locked digest from
                // the selected entry. It never trusts the source self-reference.
                expected_digest: "",
            })
            .collect();
        let plan = if let Some(names) = request.selected.as_deref() {
            crate::install_plan::plan_ci_selected_set(
                mutation
                    .before
                    .selected_bytes
                    .as_deref()
                    .ok_or(StoreError::InvalidLock)?,
                &candidates,
                names,
            )?
        } else {
            mutation.before.plan_ci(&candidates)?
        };
        let input = StageInput {
            snapshot: &mutation.before,
            plan: &plan,
            candidates: &candidates,
            sources,
            mode: if request.selected.is_some() {
                StageMode::SelectedLockedReplay
            } else {
                StageMode::LockedReplay
            },
        };
        let scans = self.commit_upserts(
            &mutation,
            &input,
            options,
            crate::DbSyncOperation::Update,
            available,
        )?;
        Ok(outcome(plan, scans))
    }

    /// Remove an installed package and its detached receipt through the journal.
    /// Previously projected standalone user files are left in place.
    pub fn remove(&self, name: &str) -> Result<OperationResult, StoreError> {
        let mutation = self.begin(false)?;
        let plan = mutation.before.plan_remove(name)?;
        let (mut record, authorized) = removal_record(&mutation, name, &plan.lock_bytes)?;
        require_before(&self.config, &mutation)?;
        execute_removal(
            &mutation,
            &mut record,
            &authorized,
            &plan.lock_bytes,
            name,
            self.skill_scope,
            self.db_sync_hook
                .map(|h| h as &dyn crate::PackageDbSyncHook),
        )?;
        self.require_success(&mutation, &plan)?;
        Ok(outcome(plan, Vec::new()))
    }

    fn needs_initialization(&self) -> Result<bool, StoreError> {
        match self.config.open() {
            Ok((_, packages, _)) => persistent_lock_is_missing(&packages),
            Err(StoreError::Filesystem(error)) if missing(&error) => Ok(true),
            Err(error) => Err(error),
        }
    }

    fn preflight_initial_install(
        &self,
        candidates: &[Candidate<'_>],
        sources: &[&Materialized],
        options: OperationOptions,
    ) -> Result<(), StoreError> {
        self.require_bootstrap_authority()?;
        let existing = match Root::open(self.config.lockfile_root(), true, None) {
            Ok(root) => snapshot(&root)?.decoded_or_default()?,
            Err(error)
                if missing(&error) && self.config.lockfile_root() == self.config.scope_root() =>
            {
                LockFile::default()
            }
            Err(error) => return Err(error.into()),
        };
        let plan = crate::install_plan::plan_upsert(&existing, candidates)?;
        let mut projections = Vec::new();
        for source in sources {
            let root = Root::open(source.root(), true, None)?;
            let inspected = crate::integrity::inspect_pinned_package(&root)?;
            if inspected.digest() != source.inspection().digest()
                || inspected.declared_checksum_matches() == Some(false)
                || !inspected.action_payloads_covered()
            {
                return Err(StoreError::InvalidLock);
            }
            crate::scanner::check(&root, options.scan_mode, ContainerRequest::Off, |_| false)?;
            if let Some((_, workflow)) = &inspected.manifests().workflow {
                projections.extend(crate::skills::plan_skill_projections(
                    &root,
                    workflow,
                    self.skill_scope,
                )?);
            }
        }
        crate::skills::preflight_skill_projections(&projections, options.overwrite)?;
        if !options.overwrite {
            let packages = match self.config.open() {
                Ok((_, packages, _)) => Some(packages),
                Err(StoreError::Filesystem(error)) if missing(&error) => None,
                Err(error) => return Err(error),
            };
            for change in plan.changes {
                if let Change::Upsert(name) = change {
                    let installed = packages
                        .as_ref()
                        .map(|root| observe_target(root, &package_filesystem_key(&name)))
                        .transpose()
                        .map_err(|_| StoreError::Changed)?
                        .flatten()
                        .is_some();
                    if existing.packages.contains_key(&name) || installed {
                        return Err(StoreError::AlreadyInstalled(name));
                    }
                }
            }
        }
        Ok(())
    }

    fn require_bootstrap_authority(&self) -> Result<(), StoreError> {
        match self.config.open() {
            Ok((_, packages, _)) => require_fresh_packages(&packages)?,
            Err(StoreError::Filesystem(error)) if missing(&error) => {}
            Err(error) => return Err(error),
        }
        match Root::open(self.config.lockfile_root(), true, None) {
            Ok(lockfile) => require_fresh_lockfile_root(&lockfile),
            Err(error)
                if missing(&error) && self.config.lockfile_root() == self.config.scope_root() =>
            {
                Ok(())
            }
            Err(error) => Err(error.into()),
        }
    }

    fn initialize_layout(&self) -> Result<(), StoreError> {
        self.require_bootstrap_authority()?;
        let scope = match Root::open(self.config.scope_root(), true, None) {
            Ok(scope) => scope,
            Err(error) if missing(&error) => {
                let base = match self.skill_scope {
                    SkillScope::Project { working_directory } => working_directory,
                    SkillScope::User { home_directory, .. } => home_directory,
                };
                if self.config.scope_root().as_os_str() != base.join(".noko").as_os_str() {
                    return Err(error.into());
                }
                let parent = Root::open(base, true, None)?;
                if parent.stable_path()?.as_os_str() != base.as_os_str() {
                    return Err(StoreError::Changed);
                }
                make_directory(&parent, ".noko")?
            }
            Err(error) => return Err(error.into()),
        };
        make_directory(&scope, "packages")?;
        Ok(())
    }

    fn begin(&self, initialize: bool) -> Result<Mutation, StoreError> {
        let (scope, packages, lockfile) = self.config.open()?;
        let guard = if initialize && persistent_lock_is_missing(&packages)? {
            require_fresh_packages(&packages)?;
            require_fresh_lockfile_root(&lockfile)?;
            let (current_scope, current_packages, current_lockfile) = self.config.open()?;
            if current_scope.identity() != scope.identity()
                || current_packages.identity() != packages.identity()
                || current_lockfile.identity() != lockfile.identity()
            {
                return Err(StoreError::Changed);
            }
            StoreGuard::exclusive(packages)?
        } else {
            StoreGuard::exclusive_existing(packages)?
        };
        require_scope(&self.config, &scope, &lockfile, &guard)?;
        self.recover(&scope, &lockfile, &guard)?;
        require_scope(&self.config, &scope, &lockfile, &guard)?;
        if pending(&guard)? {
            return Err(StoreError::PendingPackageTransaction);
        }
        let before = snapshot(&lockfile)?;
        Ok(Mutation {
            scope,
            lockfile,
            guard,
            before,
        })
    }

    fn recover(&self, scope: &Root, lockfile: &Root, guard: &StoreGuard) -> Result<(), StoreError> {
        let (selector, authorized) = authorize_pending(guard, scope, lockfile, self.skill_scope)
            .map_err(|error| match error {
                StoreError::Changed => error,
                _ => StoreError::AmbiguousPackageTransaction,
            })?;
        recover_transaction(
            scope,
            lockfile,
            guard,
            &authorized,
            selector,
            self.skill_scope,
            self.db_sync_hook
                .map(|h| h as &dyn crate::PackageDbSyncHook),
        )?;
        assembly_checkpoint::recover(guard)?;
        if let Some(hook) = self.db_sync_hook {
            if guard.has_pending_journal()? {
                return Err(StoreError::PendingPackageTransaction);
            }
            let canonical_scope = self
                .config
                .scope_root()
                .canonicalize()
                .map_err(|error| StoreError::Transaction(error.to_string()))?;
            hook.on_clean_store_startup(&canonical_scope)
                .map_err(StoreError::Transaction)?;
        }
        Ok(())
    }

    fn commit_upserts(
        &self,
        mutation: &Mutation,
        input: &StageInput<'_>,
        options: OperationOptions,
        operation: crate::DbSyncOperation,
        available: impl FnMut(&str) -> bool,
    ) -> Result<Vec<CheckResult>, StoreError> {
        if input.plan.changes.is_empty() {
            require_before(&self.config, mutation)?;
            return Ok(Vec::new());
        }
        let options = StageOptions {
            skill_scope: self.skill_scope,
            overwrite: options.overwrite,
            scan_mode: options.scan_mode,
            container: options.container,
        };
        let staged = stage_owned(
            &mutation.scope,
            &mutation.lockfile,
            &mutation.guard,
            input,
            options,
            available,
        )?;
        let commit = (|| {
            require_before(&self.config, mutation)?;
            staged.require_unchanged_skills()?;
            execute_upserts(
                mutation,
                &staged.batch,
                &input.plan.lock_bytes,
                input.mode,
                operation,
                self.skill_scope,
                self.db_sync_hook
                    .map(|h| h as &dyn crate::PackageDbSyncHook),
            )?;
            self.require_success(mutation, input.plan)
        })();
        let scans = staged.batch.scans.clone();
        staged.finish(&mutation.guard, commit)?;
        Ok(scans)
    }

    fn require_success(&self, mutation: &Mutation, plan: &InstallPlan) -> Result<(), StoreError> {
        require_scope(
            &self.config,
            &mutation.scope,
            &mutation.lockfile,
            &mutation.guard,
        )?;
        if pending(&mutation.guard)?
            || snapshot(&mutation.lockfile)?.selected_bytes.as_deref()
                != Some(plan.lock_bytes.as_slice())
        {
            return Err(StoreError::Changed);
        }
        Ok(())
    }
}

fn persistent_lock_is_missing(packages: &Root) -> Result<bool, StoreError> {
    match packages.stat_at(".packages.lock") {
        Ok(_) => Ok(false),
        Err(error) if missing(&error) => Ok(true),
        Err(error) => Err(error.into()),
    }
}

fn require_fresh_packages(packages: &Root) -> Result<(), StoreError> {
    const RESERVED: &[&str] = &[
        ".pkg-txn-stage-",
        ".pkg-txn-prepared-",
        ".pkg-txn.json.tmp-",
        ".noko-pkg-stage-",
        ".noko-pkg-backup-",
        ".noko-pkg-discard-",
        ".noko-pkg-assembly-retired-",
        ".noko-skill-stage-",
        ".noko-skill-backup-",
        ".noko-skill-discard-",
        ".noko-skill-assembly-retired-",
        ".noko-skill-transfer-",
        ".noko-target-transfer-",
        ".noko-receipt-input-",
        ".noko-receipt-stage-",
        ".noko-receipt-backup-",
        ".noko-receipt-discard-",
        ".noko-retirement-",
    ];
    reject_bootstrap_entries(packages, &[super::JOURNAL, ".pkg-admissions"], RESERVED)
}

fn require_fresh_lockfile_root(lockfile: &Root) -> Result<(), StoreError> {
    reject_bootstrap_entries(
        lockfile,
        &[],
        &[
            ".noko-lock-stage-",
            ".noko-lock-backup-",
            ".noko-retirement-",
        ],
    )
}

fn reject_bootstrap_entries(
    root: &Root,
    names: &[&str],
    prefixes: &[&str],
) -> Result<(), StoreError> {
    for name in root.names_at("")? {
        let normalized = name.to_ascii_lowercase();
        if names.contains(&normalized.as_str())
            || prefixes.iter().any(|prefix| normalized.starts_with(prefix))
        {
            // Inspect the reserved leaf without following it. Even malformed
            // transaction evidence rules out adopting a new persistent lock.
            root.stat_at(&name)?;
            return Err(StoreError::AmbiguousPackageTransaction);
        }
    }
    root.require_identity()?;
    Ok(())
}

fn make_directory(parent: &Root, name: &str) -> Result<Root, StoreError> {
    match parent.mkdir_at(name, 0o700) {
        Ok(()) => parent.sync_dir(SyncMode::FullBarrier)?,
        Err(FsafeError::AlreadyExists) => (),
        Err(FsafeError::Io { source, .. })
            if source.kind() == std::io::ErrorKind::AlreadyExists => {}

        Err(error) => return Err(error.into()),
    }
    let stat = parent.stat_at(name)?;
    if stat.info.kind != FileKind::Directory
        || !parent.names_at("")?.iter().any(|leaf| leaf == name)
    {
        return Err(StoreError::Changed);
    }
    let directory = parent.open_dir(name)?;
    if directory.identity() != stat.info.identity {
        return Err(StoreError::Changed);
    }
    Ok(directory)
}

fn require_before(config: &StoreConfig, mutation: &Mutation) -> Result<(), StoreError> {
    require_scope(config, &mutation.scope, &mutation.lockfile, &mutation.guard)?;
    if pending(&mutation.guard)? || snapshot(&mutation.lockfile)? != mutation.before {
        return Err(StoreError::Changed);
    }
    Ok(())
}

fn physical_present(guard: &StoreGuard, name: &str) -> Result<bool, StoreError> {
    observe_target(guard.root(), &package_filesystem_key(name))
        .map(|observed| observed.is_some())
        .map_err(|_| StoreError::Changed)
}

fn outcome(plan: InstallPlan, scans: Vec<CheckResult>) -> OperationResult {
    OperationResult {
        lock: plan.lock,
        changes: plan.changes,
        scans,
    }
}

fn removal_record(
    mutation: &Mutation,
    name: &str,
    new_lock: &[u8],
) -> Result<(Record, HashSet<String>), StoreError> {
    let package = package_filesystem_key(name);
    let receipt = admission_receipt_path(name)?;
    let id = uuid::Uuid::new_v4().to_string();
    let mut targets = Vec::new();
    for (relative, kind, physical_kind, prefix) in [
        (
            package.as_str(),
            TargetKind::Package,
            FileKind::Directory,
            "pkg",
        ),
        (
            receipt.as_str(),
            TargetKind::Receipt,
            FileKind::Regular,
            "receipt",
        ),
    ] {
        let Some(before_digest) =
            observe_target(mutation.guard.root(), relative).map_err(|_| StoreError::Changed)?
        else {
            if kind == TargetKind::Package {
                return Err(StoreError::NotInstalled(name.into()));
            }
            continue;
        };
        if mutation.guard.root().stat_at(relative)?.info.kind != physical_kind {
            return Err(StoreError::Changed);
        }
        let (parent, leaf) = noko_fsafe::split_leaf(relative)?;
        let live = format!("packages/{relative}");
        let backup = if parent.is_empty() {
            format!("packages/.noko-{prefix}-backup-{id}/{leaf}")
        } else {
            format!("packages/{parent}/.noko-{prefix}-backup-{id}/{leaf}")
        };
        // Both paths derive exclusively from the validated lock entry name.
        targets.push(Target {
            kind,
            live_path: live,
            backup_path: backup,
            before_digest: Some(before_digest),
            after_digest: None,
        });
    }
    let authorized = targets
        .iter()
        .map(|target| target.live_path.clone())
        .collect();
    let before_lock_digest = mutation.before.canonical_bytes.as_deref().map(raw_digest);
    let after_lock_digest = raw_digest(new_lock);
    let record = Record {
        transaction_id: id,
        phase: Phase::Preparing,
        db_sync_intent: None,
        lock_changed: before_lock_digest.as_deref() != Some(after_lock_digest.as_str()),
        before_lock_digest,
        after_lock_digest,
        lock_authority: Some(LockAuthority {
            root: mutation
                .lockfile
                .stable_path()?
                .to_str()
                .ok_or(StoreError::InvalidLock)?
                .into(),
            selector: LockSelector::Canonical,
            legacy_source_digest: migration_source(&mutation.before, LockSelector::Canonical),
        }),
        flat_authority: None,
        assembly: None,
        target_retirement: None,
        targets,
    };
    Ok((record, authorized))
}

fn migration_source(before: &LockSnapshot, selector: LockSelector) -> Option<String> {
    if selector == LockSelector::Canonical
        && before.selected_name == Some(crate::lockfile::LOCKFILE_NAMES[1])
    {
        before.selected_bytes.as_deref().map(raw_digest)
    } else {
        None
    }
}

// The engine bridge uses the same retained guard and configured roots.
fn recover_transaction(
    scope: &Root,
    lockfile: &Root,
    guard: &StoreGuard,
    authorized: &HashSet<String>,
    selector: LockSelector,
    skill_scope: SkillScope<'_>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), StoreError> {
    let roots =
        store_txn::TransactionRoots::new(scope, lockfile, selector).with_skill_scope(skill_scope);
    store_txn::recover_with_hook(guard, &roots, authorized, hook).map_err(|error| match error {
        store_txn::TransactionError::DbSync(message) => StoreError::Transaction(message),
        _ => StoreError::AmbiguousPackageTransaction,
    })
}

fn execute_upserts(
    mutation: &Mutation,
    batch: &super::StagedBatch,
    new_lock: &[u8],
    mode: StageMode,
    operation: crate::DbSyncOperation,
    skill_scope: SkillScope<'_>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), StoreError> {
    let selector = match mode {
        StageMode::LockedReplay | StageMode::SelectedLockedReplay
            if mutation.before.selected_name == Some(crate::lockfile::LOCKFILE_NAMES[1]) =>
        {
            LockSelector::Legacy
        }
        _ => LockSelector::Canonical,
    };
    let roots = store_txn::TransactionRoots::new(&mutation.scope, &mutation.lockfile, selector)
        .with_skill_scope(skill_scope)
        .with_migration_source(migration_source(&mutation.before, selector));
    store_txn::execute_batch_with_hook(
        &mutation.guard,
        &roots,
        batch,
        &HashSet::new(),
        new_lock,
        operation,
        hook,
    )
    .map_err(|error| StoreError::Transaction(error.to_string()))
}

fn execute_removal(
    mutation: &Mutation,
    record: &mut Record,
    authorized: &HashSet<String>,
    new_lock: &[u8],
    removed_package: &str,
    skill_scope: SkillScope<'_>,
    hook: Option<&dyn crate::PackageDbSyncHook>,
) -> Result<(), StoreError> {
    let roots = store_txn::TransactionRoots::new(
        &mutation.scope,
        &mutation.lockfile,
        LockSelector::Canonical,
    )
    .with_skill_scope(skill_scope);
    roots
        .bind_flat_authority(&mutation.guard, record, authorized)
        .map_err(|error| StoreError::Transaction(error.to_string()))?;
    store_txn::execute_removal_with_hook(
        &mutation.guard,
        &roots,
        record,
        authorized,
        new_lock,
        removed_package,
        hook,
    )
    .map_err(|error| StoreError::Transaction(error.to_string()))
}

#[cfg(test)]
mod recovery_tests;

#[cfg(test)]
mod legacy_recovery_tests;
