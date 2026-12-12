//! Idempotent `noko package sync` reconciliation and DB-sync hook wiring (D39 §5.2–§5.3).
#![forbid(unsafe_code)]

use std::{
    collections::BTreeMap,
    io::ErrorKind,
    path::{Path, PathBuf},
};

use noko_fsafe::{FsafeError, Root};
use noko_pkg::{
    DbSyncIntent, DbSyncPrepareContext, PackageDbSyncHook,
    index::package_filesystem_key,
    installed::{InstalledError, InstalledReader},
    integrity::inspect_pinned_package,
    lockfile::{LOCKFILE_NAMES, LockFile},
    store_lock::StoreGuard,
};
use noko_registry::{IntegrityStatus, PackageManifestView, bundle::resolved::BundleSource};
use noko_store_sqlite::workflows::{
    AdmittedWorkflow, CallerVisibility, PackageOwner, PackageScope as DbPackageScope,
    WorkflowCatalogError, reconcile_verified_store_sync,
};
#[cfg(test)]
use noko_workflow::model::PluginId;
use noko_workflow::validate::{PluginCatalog, ValidationContext};
use ring::digest::{Context, SHA256};
use serde::Serialize;

use crate::{
    cli::exit::ExitStatus,
    composition::{
        Composition,
        execution::build::db_stage::materialize_bundle_for_db,
        package_sync::{SqlitePackageDbSyncHook, resolve_parent_under_held_guard},
        session_store::LocalSessionStore,
    },
};

/// Actionable diagnostic emitted whenever an installed package store is not synced to SQLite.
pub(super) const UNSYNCED_HINT: &str =
    "package store not synced to database; run 'noko package sync'";

const MAX_LOCKFILE_BYTES: u64 = 16 * 1024 * 1024;

/// Scope selector for `noko package sync [--scope user|project|all]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SyncScope {
    User,
    Project,
    All,
}

impl SyncScope {
    pub(super) fn parse(raw: Option<&str>) -> Result<Self, String> {
        match raw {
            None | Some("all") => Ok(Self::All),
            Some("user") => Ok(Self::User),
            Some("project") => Ok(Self::Project),
            Some(other) => Err(format!(
                "scope must be user, project, or all (got '{other}')"
            )),
        }
    }

    fn scopes(self) -> &'static [DbPackageScope] {
        match self {
            Self::User => &[DbPackageScope::User],
            Self::Project => &[DbPackageScope::Project],
            // Sync user before project so project packages extending user workflows resolve cleanly.
            Self::All => &[DbPackageScope::User, DbPackageScope::Project],
        }
    }
}

/// Structured diagnostic for an unsynced package store reported by `status`/`list`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct SyncHint {
    pub scope: &'static str,
    pub store_root: String,
    pub hint: &'static str,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct SyncDiagnostic {
    scope: &'static str,
    package: Option<String>,
    workflow_id: Option<String>,
    reason: String,
}

impl SyncDiagnostic {
    fn store(scope: DbPackageScope, reason: impl Into<String>) -> Self {
        Self {
            scope: scope.as_str(),
            package: None,
            workflow_id: None,
            reason: reason.into(),
        }
    }

    fn package(
        scope: DbPackageScope,
        package: impl Into<String>,
        reason: impl Into<String>,
    ) -> Self {
        Self {
            scope: scope.as_str(),
            package: Some(package.into()),
            workflow_id: None,
            reason: reason.into(),
        }
    }

    fn workflow(
        scope: DbPackageScope,
        package: Option<String>,
        workflow_id: impl Into<String>,
        reason: impl Into<String>,
    ) -> Self {
        Self {
            scope: scope.as_str(),
            package,
            workflow_id: Some(workflow_id.into()),
            reason: reason.into(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct ScopeSyncReport {
    scope: &'static str,
    store_root: String,
    lock_digest: String,
    packages: usize,
    inserted: usize,
    updated: usize,
    unchanged: usize,
    pruned: usize,
}

/// Build the trusted plugin catalog for workflow validation at admission time,
/// including built-ins and enabled admitted linked/installed plugins.
#[must_use]
pub(super) fn default_plugin_catalog_for(ctx: &Composition) -> PluginCatalog {
    crate::commands::workflow::db_helpers::trusted_plugin_catalog_for(ctx)
}

/// Build the default builtin plugin catalog used for unit tests without a `Composition`.
#[cfg(test)]
#[must_use]
pub(super) fn default_plugin_catalog() -> PluginCatalog {
    let allowed = noko_server::builtin_execution::LOCAL_DATA_BUILTINS
        .iter()
        .filter_map(|id| PluginId::new(*id).ok())
        .collect();
    PluginCatalog { allowed }
}

/// Compute lowercase 64-hex SHA-256 digest of raw bytes.
#[must_use]
pub(super) fn sha256_hex(bytes: &[u8]) -> String {
    let mut ctx = Context::new(&SHA256);
    ctx.update(bytes);
    let digest = ctx.finish();
    let mut hex = String::with_capacity(64);
    for byte in digest.as_ref() {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{byte:02x}");
    }
    hex
}

/// Strip the optional `"sha256:"` prefix from a package-store lockfile digest to obtain raw 64-hex.
#[must_use]
pub(super) fn normalize_lock_digest(raw: &str) -> &str {
    raw.strip_prefix("sha256:").unwrap_or(raw)
}

/// Adapter normalizing `"sha256:"`-prefixed lockfile digests emitted by `noko-pkg`
/// into the raw 64-hex format expected by `noko-store-sqlite`.
pub(super) struct NormalizedPackageDbSyncHook(SqlitePackageDbSyncHook);

impl PackageDbSyncHook for NormalizedPackageDbSyncHook {
    fn prepare_intent(
        &self,
        guard: &StoreGuard,
        context: &DbSyncPrepareContext,
    ) -> Result<Option<DbSyncIntent>, String> {
        let mut normalized = context.clone();
        normalized.before_lock_digest = normalized
            .before_lock_digest
            .as_deref()
            .map(|d| normalize_lock_digest(d).to_owned());
        normalized.after_lock_digest =
            normalize_lock_digest(&normalized.after_lock_digest).to_owned();
        self.0.prepare_intent(guard, &normalized)
    }

    fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String> {
        self.0.verify_recovery_authority(intent)
    }

    fn on_roll_forward(&self, intent: &DbSyncIntent) -> Result<(), String> {
        self.0.on_roll_forward(intent)
    }

    fn on_roll_back(&self, intent: &DbSyncIntent) -> Result<(), String> {
        self.0.on_roll_back(intent)
    }

    fn on_clean_store_startup(&self, canonical_store_root: &Path) -> Result<(), String> {
        self.0.on_clean_store_startup(canonical_store_root)
    }
}

/// Build the SQLite package DB sync hook targeting the configured database.
pub(super) fn build_sync_hook(
    ctx: &Composition,
    scope: DbPackageScope,
) -> Result<NormalizedPackageDbSyncHook, String> {
    let db_path = ctx
        .runtime_config()
        .map_err(|e| e.to_string())?
        .paths
        .database
        .clone();
    Ok(NormalizedPackageDbSyncHook(SqlitePackageDbSyncHook::new(
        db_path,
        scope,
        default_plugin_catalog_for(ctx),
    )))
}

/// Check whether an installed store's trusted lockfile digest matches SQLite `package_sync_state`.
/// Returns `Some(SyncHint)` whenever a trusted lockfile is present and unsynced or behind.
pub(super) fn check_store_sync_hint(
    ctx: &Composition,
    scope: DbPackageScope,
    store_root: &Path,
    lock_digest: Option<&str>,
) -> Option<SyncHint> {
    let digest = lock_digest?;
    let canonical_root = store_root
        .canonicalize()
        .unwrap_or_else(|_| store_root.to_path_buf());
    let root_str = canonical_root.to_string_lossy().into_owned();
    let db_path = match ctx.runtime_config() {
        Ok(cfg) => cfg.paths.database.clone(),
        Err(_) => {
            return Some(SyncHint {
                scope: scope.as_str(),
                store_root: root_str,
                hint: UNSYNCED_HINT,
            });
        }
    };
    if !db_path.exists() {
        return Some(SyncHint {
            scope: scope.as_str(),
            store_root: root_str,
            hint: UNSYNCED_HINT,
        });
    }
    let normalized = normalize_lock_digest(digest);
    let synced = noko_store_sqlite::schema::open_db_file_strict_read_only(&db_path)
        .ok()
        .and_then(|db| {
            db.connection()
                .query_row(
                    "SELECT lock_digest FROM package_sync_state WHERE store_scope = ?1 AND store_root = ?2",
                    [scope.as_str(), root_str.as_str()],
                    |row| row.get::<_, String>(0),
                )
                .ok()
        })
        .is_some_and(|stored| stored == normalized);
    if synced {
        None
    } else {
        Some(SyncHint {
            scope: scope.as_str(),
            store_root: root_str,
            hint: UNSYNCED_HINT,
        })
    }
}

/// Execute `noko package sync [--scope user|project|all] [--output text|json]`.
pub(super) fn run_sync(
    ctx: &Composition,
    scope: SyncScope,
    output_json: bool,
) -> Result<ExitStatus, String> {
    let plugin_catalog = default_plugin_catalog_for(ctx);
    let validation_ctx = ValidationContext {
        catalog: &plugin_catalog,
        actions: &[],
    };
    let cwd = ctx.cwd.canonicalize().map_err(|e| e.to_string())?;
    let home = ctx.home.canonicalize().map_err(|e| e.to_string())?;

    let mut reports = Vec::new();
    for target_scope in scope.scopes() {
        let (store_root, lockfile_root) = match target_scope {
            DbPackageScope::User => {
                let root = home.join(".noko");
                (root.clone(), root)
            }
            DbPackageScope::Project => (cwd.join(".noko"), cwd.clone()),
        };
        match sync_single_store(
            ctx,
            *target_scope,
            &store_root,
            &lockfile_root,
            &validation_ctx,
        ) {
            Ok(Some(report)) => reports.push(report),
            Ok(None) => {}
            Err(diag) => {
                emit_sync_error(&diag, output_json)?;
                return Ok(ExitStatus::Failure);
            }
        }
    }

    if output_json {
        println!(
            "{}",
            serde_json::to_string(&serde_json::json!({
                "ok": true,
                "scopes": reports,
            }))
            .map_err(|e| e.to_string())?
        );
    } else if reports.is_empty() {
        println!("no package stores found to sync");
    } else {
        for report in &reports {
            println!(
                "synced {} ({}): packages={} inserted={} updated={} unchanged={} pruned={}",
                report.scope,
                report.store_root,
                report.packages,
                report.inserted,
                report.updated,
                report.unchanged,
                report.pruned
            );
        }
    }
    Ok(ExitStatus::Success)
}

fn emit_sync_error(diag: &SyncDiagnostic, output_json: bool) -> Result<(), String> {
    if output_json {
        println!(
            "{}",
            serde_json::to_string(&serde_json::json!({
                "ok": false,
                "error": diag,
            }))
            .map_err(|e| e.to_string())?
        );
    } else {
        let pkg = diag.package.as_deref().unwrap_or("-");
        let wf = diag.workflow_id.as_deref().unwrap_or("-");
        eprintln!(
            "package sync failed (scope={} package={} workflowId={}): {}",
            diag.scope, pkg, wf, diag.reason
        );
    }
    Ok(())
}

struct VerifiedInstalledPackage {
    name: String,
    version: Option<String>,
    location: PathBuf,
    view: PackageManifestView,
}

fn sync_single_store(
    ctx: &Composition,
    scope: DbPackageScope,
    store_root: &Path,
    lockfile_root: &Path,
    validation_ctx: &ValidationContext<'_>,
) -> Result<Option<ScopeSyncReport>, SyncDiagnostic> {
    let packages_dir = store_root.join("packages");
    match std::fs::symlink_metadata(&packages_dir) {
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
        Err(err) => {
            return Err(SyncDiagnostic::store(
                scope,
                format!(
                    "cannot inspect package store '{}': {err}",
                    packages_dir.display()
                ),
            ));
        }
        Ok(_) => {}
    }

    if packages_dir.join(".pkg-txn.json").exists() {
        return Err(SyncDiagnostic::store(scope, "pending package transaction"));
    }

    match std::fs::symlink_metadata(packages_dir.join(".packages.lock")) {
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
        Err(err) => {
            return Err(SyncDiagnostic::store(
                scope,
                format!("cannot inspect store lock: {err}"),
            ));
        }
        Ok(_) => {}
    }

    let canonical_store_root = store_root.canonicalize().map_err(|e| {
        SyncDiagnostic::store(scope, format!("cannot canonicalize store root: {e}"))
    })?;
    let store_root_str = canonical_store_root.to_string_lossy().into_owned();
    let reader = InstalledReader::new(packages_dir, lockfile_root.to_path_buf());

    let inner = reader.with_shared_guard_and_lock_digest(|guard, observed_lock_digest| {
        let outcome = reconcile_under_shared_guard(
            ctx,
            scope,
            &canonical_store_root,
            &store_root_str,
            lockfile_root,
            guard,
            observed_lock_digest,
            validation_ctx,
        );
        Ok(outcome)
    });

    match inner {
        Ok(outcome) => outcome,
        Err(InstalledError::PendingPackageTransaction) => {
            let hook = build_sync_hook(ctx, scope)
                .map_err(|reason| SyncDiagnostic::store(scope, reason))?;
            let skill_scope = match scope {
                DbPackageScope::User => noko_pkg::skills::SkillScope::User {
                    home_directory: &ctx.home,
                    codex_home: None,
                },
                DbPackageScope::Project => noko_pkg::skills::SkillScope::Project {
                    working_directory: lockfile_root,
                },
            };
            let pkg_store = noko_pkg::package_store::PackageStore::new(
                noko_pkg::package_store::StoreConfig::with_lockfile_root(
                    store_root.to_path_buf(),
                    lockfile_root.to_path_buf(),
                ),
                skill_scope,
            )
            .with_db_sync_hook(&hook);
            pkg_store
                .read(true, |_, _, _, _| Ok(()))
                .map_err(|err| SyncDiagnostic::store(scope, err.to_string()))?;
            let retried =
                reader.with_shared_guard_and_lock_digest(|guard, observed_lock_digest| {
                    let outcome = reconcile_under_shared_guard(
                        ctx,
                        scope,
                        &canonical_store_root,
                        &store_root_str,
                        lockfile_root,
                        guard,
                        observed_lock_digest,
                        validation_ctx,
                    );
                    Ok(outcome)
                });
            match retried {
                Ok(outcome) => outcome,
                Err(err) => Err(SyncDiagnostic::store(scope, err.to_string())),
            }
        }
        Err(err) => Err(SyncDiagnostic::store(scope, err.to_string())),
    }
}

#[allow(clippy::too_many_arguments)]
fn reconcile_under_shared_guard(
    ctx: &Composition,
    scope: DbPackageScope,
    canonical_store_root: &Path,
    store_root_str: &str,
    lockfile_root: &Path,
    guard: &StoreGuard,
    observed_lock_digest: Option<&str>,
    validation_ctx: &ValidationContext<'_>,
) -> Result<Option<ScopeSyncReport>, SyncDiagnostic> {
    let Some(raw_lock_digest) = observed_lock_digest else {
        return Ok(None);
    };
    let lock_digest = normalize_lock_digest(raw_lock_digest);

    let lock = read_verified_lockfile(lockfile_root, lock_digest)
        .map_err(|reason| SyncDiagnostic::store(scope, reason))?;
    let session_store =
        LocalSessionStore::open(ctx).map_err(|e| SyncDiagnostic::store(scope, e.to_string()))?;
    let session_store = &session_store;

    let mut verified_packages = Vec::with_capacity(lock.packages.len());
    let mut in_batch_workflows: BTreeMap<String, PathBuf> = BTreeMap::new();

    for (pkg_name, entry) in &lock.packages {
        let key = package_filesystem_key(pkg_name);
        let pkg_root = guard.root().open_dir(&key).map_err(|e| {
            SyncDiagnostic::package(
                scope,
                pkg_name,
                format!("cannot open installed package directory: {e}"),
            )
        })?;
        let location = pkg_root.stable_path().map_err(|e| {
            SyncDiagnostic::package(scope, pkg_name, format!("cannot resolve package path: {e}"))
        })?;
        let inspection = inspect_pinned_package(&pkg_root).map_err(|e| {
            SyncDiagnostic::package(
                scope,
                pkg_name,
                format!("package integrity check failed: {e}"),
            )
        })?;
        let expected_digest = entry.trusted_digest().map_err(|e| {
            SyncDiagnostic::package(scope, pkg_name, format!("invalid lockfile digest: {e}"))
        })?;
        let view = inspection
            .registry_view(Some(expected_digest))
            .map_err(|e| {
                SyncDiagnostic::package(scope, pkg_name, format!("invalid package manifest: {e}"))
            })?;
        if view.integrity != IntegrityStatus::Verified || view.name != entry.name {
            return Err(SyncDiagnostic::package(
                scope,
                pkg_name,
                "installed package digest mismatch against trusted lockfile",
            ));
        }

        for wf_entry in &view.workflows {
            let wf_path = if wf_entry.path.as_os_str().is_empty() {
                location.clone()
            } else {
                location.join(&wf_entry.path)
            };
            in_batch_workflows.insert(wf_entry.id.clone(), wf_path);
        }

        verified_packages.push(VerifiedInstalledPackage {
            name: pkg_name.clone(),
            version: entry.version.clone().or_else(|| Some(view.version.clone())),
            location,
            view,
        });
    }

    let visibility = CallerVisibility {
        project_store_root: (scope == DbPackageScope::Project).then(|| store_root_str.to_owned()),
        requested_scope: None,
    };

    let mut admitted_by_package: Vec<(PackageOwner, Vec<AdmittedWorkflow>)> =
        Vec::with_capacity(verified_packages.len());
    let mut workflow_to_package: BTreeMap<String, String> = BTreeMap::new();

    for pkg in &verified_packages {
        let mut admitted = Vec::with_capacity(pkg.view.workflows.len());
        for wf_entry in &pkg.view.workflows {
            let wf_path = if wf_entry.path.as_os_str().is_empty() {
                pkg.location.clone()
            } else {
                pkg.location.join(&wf_entry.path)
            };
            let wf = materialize_bundle_for_db(
                &wf_path,
                |parent_id| {
                    if let Some(local_path) = in_batch_workflows.get(parent_id) {
                        return Ok(BundleSource::direct(local_path)?);
                    }
                    resolve_parent_under_held_guard(
                        &session_store.store,
                        &visibility,
                        parent_id,
                        guard,
                        canonical_store_root,
                        Some(lock_digest),
                    )
                },
                validation_ctx,
            )
            .map_err(|e| {
                SyncDiagnostic::workflow(
                    scope,
                    Some(pkg.name.clone()),
                    wf_entry.id.clone(),
                    e.to_string(),
                )
            })?;
            workflow_to_package.insert(wf.id.clone(), pkg.name.clone());
            admitted.push(wf);
        }

        admitted_by_package.push((
            PackageOwner {
                scope,
                store_root: store_root_str.to_owned(),
                package_name: pkg.name.clone(),
                package_version: pkg.version.clone(),
            },
            admitted,
        ));
    }

    let summary = reconcile_verified_store_sync(
        &session_store.store,
        scope,
        store_root_str,
        lock_digest,
        &admitted_by_package,
    )
    .map_err(|err| map_catalog_error(scope, &workflow_to_package, err))?;

    Ok(Some(ScopeSyncReport {
        scope: scope.as_str(),
        store_root: store_root_str.to_owned(),
        lock_digest: lock_digest.to_owned(),
        packages: verified_packages.len(),
        inserted: summary.inserted,
        updated: summary.updated,
        unchanged: summary.unchanged,
        pruned: summary.pruned,
    }))
}

fn read_verified_lockfile(lockfile_root: &Path, expected_digest: &str) -> Result<LockFile, String> {
    let root = Root::open(lockfile_root, true, None)
        .map_err(|e| format!("cannot open lockfile root: {e}"))?;
    for name in LOCKFILE_NAMES {
        match root.read_file(name, MAX_LOCKFILE_BYTES) {
            Ok(bytes) => {
                let actual = sha256_hex(&bytes);
                if actual != expected_digest {
                    return Err(format!(
                        "lockfile '{name}' changed during sync verification (digest mismatch)"
                    ));
                }
                return LockFile::decode(&bytes)
                    .map_err(|e| format!("invalid lockfile '{name}': {e}"));
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => continue,
            Err(err) => return Err(format!("cannot read lockfile '{name}': {err}")),
        }
    }
    Err("trusted lockfile disappeared during sync".into())
}

fn map_catalog_error(
    scope: DbPackageScope,
    wf_to_pkg: &BTreeMap<String, String>,
    err: WorkflowCatalogError,
) -> SyncDiagnostic {
    match &err {
        WorkflowCatalogError::OwnershipConflict { id, .. }
        | WorkflowCatalogError::PackageWorkflowConflict { id, .. }
        | WorkflowCatalogError::WorkflowAlreadyExists { id } => SyncDiagnostic::workflow(
            scope,
            wf_to_pkg.get(id).cloned(),
            id.clone(),
            err.to_string(),
        ),
        WorkflowCatalogError::WorkflowIdClaimed { claim } => SyncDiagnostic::workflow(
            scope,
            wf_to_pkg.get(&claim.workflow_id).cloned(),
            claim.workflow_id.clone(),
            err.to_string(),
        ),
        WorkflowCatalogError::InvalidWorkflowId(id) => SyncDiagnostic::workflow(
            scope,
            wf_to_pkg.get(id).cloned(),
            id.clone(),
            err.to_string(),
        ),
        _ => SyncDiagnostic::store(scope, err.to_string()),
    }
}

#[cfg(test)]
#[path = "sync_tests.rs"]
mod tests;
