//! Journal-bound package-to-SQLite workflow synchronization hook (D39 §5.2).
#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};

use noko_fsafe::{FsafeError, Root};
use noko_pkg::{
    DbSyncIntent, DbSyncOperation, DbSyncPrepareContext, PackageDbSyncHook,
    integrity::inspect_pinned_package,
    store_lock::{StoreGuard, StoreLockError},
};
use noko_registry::bundle::resolved::{BundleError, BundleSource};
use noko_store_sqlite::{
    SqliteStore,
    workflows::{
        AdmittedWorkflow, CallerVisibility, PackageOwner, PackageScope, PackageSyncOperation,
        RecoveryAuthorityBinding, WorkflowCatalogError, WorkflowClaim, WorkflowSourceKind,
        cleanup_orphaned_claims_for_store, cleanup_single_orphaned_claim, lookup_visible_workflow,
        preflight_claim_and_stage_multi_package_batch, read_package_sync_state,
        read_workflow_assets, replay_staged_sync_batch, rollback_staged_sync_batch,
        verify_recovery_authority_non_mutating,
    },
};
use noko_workflow::validate::{PluginCatalog, ValidationContext};

use crate::composition::execution::{
    build::db_stage::materialize_bundle_for_db, resolve::lockfile_root_for,
};

/// SQLite-backed implementation of [`PackageDbSyncHook`] for D39 §5.2.
pub struct SqlitePackageDbSyncHook {
    db_path: PathBuf,
    scope: PackageScope,
    plugin_catalog: PluginCatalog,
}

impl SqlitePackageDbSyncHook {
    /// Create a package DB sync hook targeting the configured SQLite database path.
    #[must_use]
    pub fn new(db_path: PathBuf, scope: PackageScope, plugin_catalog: PluginCatalog) -> Self {
        Self {
            db_path,
            scope,
            plugin_catalog,
        }
    }

    fn binding(intent: &DbSyncIntent) -> RecoveryAuthorityBinding {
        RecoveryAuthorityBinding {
            target_db_authority_id: intent.target_db_authority_id.clone(),
            target_db_path: PathBuf::from(&intent.target_db_path),
        }
    }

    fn canonical_db_path(&self) -> Result<String, String> {
        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| "configured database path has no parent".to_owned())?;
        let file_name = self
            .db_path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| "configured database path has invalid filename".to_owned())?;
        let canonical_parent = std::fs::canonicalize(parent)
            .map_err(|e| format!("cannot canonicalize database parent: {e}"))?;
        Ok(canonical_parent
            .join(file_name)
            .to_string_lossy()
            .into_owned())
    }
}

impl PackageDbSyncHook for SqlitePackageDbSyncHook {
    fn prepare_intent(
        &self,
        guard: &StoreGuard,
        context: &DbSyncPrepareContext,
    ) -> Result<Option<DbSyncIntent>, String> {
        guard
            .require_exclusive()
            .map_err(|e| format!("exclusive store guard required: {e}"))?;
        guard
            .require_current_lock()
            .map_err(|e| format!("store lock invalid: {e}"))?;

        let parent = self
            .db_path
            .parent()
            .ok_or_else(|| "configured database path has no parent".to_owned())?;
        noko_fsafe::ensure_private_dir(parent, &Default::default())
            .map_err(|e| format!("prepare database parent: {e}"))?;
        let db = noko_store_sqlite::schema::open_db_file(&self.db_path)
            .map_err(|e| format!("open configured database: {e}"))?;
        let store = SqliteStore::from_database(db);
        let canonical_db_path = self.canonical_db_path()?;

        let op = match context.operation {
            DbSyncOperation::Install { overwrite } => PackageSyncOperation::Install { overwrite },
            DbSyncOperation::Update => PackageSyncOperation::Update,
            DbSyncOperation::Remove => PackageSyncOperation::Remove,
        };

        let before_lock_digest = context
            .before_lock_digest
            .as_deref()
            .map(normalize_lock_digest);
        let after_lock_digest = normalize_lock_digest(&context.after_lock_digest);

        let store_root_str = context.canonical_store_root.to_string_lossy().into_owned();

        let (owner, admitted_workflows): (PackageOwner, Vec<(PackageOwner, AdmittedWorkflow)>) =
            match op {
                PackageSyncOperation::Remove => {
                    let package_name = context
                        .removed_packages
                        .first()
                        .ok_or_else(|| "remove sync missing package name".to_owned())?
                        .clone();
                    (
                        PackageOwner {
                            scope: self.scope,
                            store_root: store_root_str.clone(),
                            package_name,
                            package_version: None,
                        },
                        Vec::new(),
                    )
                }
                PackageSyncOperation::Install { .. } | PackageSyncOperation::Update => {
                    let primary = context
                        .staged_packages
                        .first()
                        .ok_or_else(|| "upsert sync missing staged package".to_owned())?;
                    let validation_ctx = ValidationContext {
                        catalog: &self.plugin_catalog,
                        actions: &[],
                    };
                    let visibility = CallerVisibility {
                        project_store_root: (self.scope == PackageScope::Project)
                            .then(|| store_root_str.clone()),
                        requested_scope: None,
                    };

                    let mut admitted = Vec::new();
                    for pkg in &context.staged_packages {
                        let pkg_root = Root::open(&pkg.staged_root_path, true, None)
                            .map_err(|e| format!("open staged package '{}': {e}", pkg.name))?;
                        let inspected = inspect_pinned_package(&pkg_root)
                            .map_err(|e| format!("inspect staged package '{}': {e}", pkg.name))?;
                        let view = inspected
                            .registry_view(Some(&pkg.after_digest))
                            .map_err(|e| format!("build registry view for '{}': {e}", pkg.name))?;
                        for entry in &view.workflows {
                            let wf_path = if entry.path.as_os_str().is_empty() {
                                pkg.staged_root_path.clone()
                            } else {
                                pkg.staged_root_path.join(&entry.path)
                            };
                            let wf = materialize_bundle_for_db(
                                &wf_path,
                                |parent_id| {
                                    resolve_parent_under_held_guard(
                                        &store,
                                        &visibility,
                                        parent_id,
                                        guard,
                                        &context.canonical_store_root,
                                        before_lock_digest,
                                    )
                                },
                                &validation_ctx,
                            )
                            .map_err(|e| {
                                format!(
                                    "admit workflow '{}' in package '{}': {e}",
                                    entry.id, pkg.name
                                )
                            })?;
                            admitted.push((
                                PackageOwner {
                                    scope: self.scope,
                                    store_root: store_root_str.clone(),
                                    package_name: pkg.name.clone(),
                                    package_version: pkg.version.clone(),
                                },
                                wf,
                            ));
                        }
                    }
                    (
                        PackageOwner {
                            scope: self.scope,
                            store_root: store_root_str.clone(),
                            package_name: primary.name.clone(),
                            package_version: primary.version.clone(),
                        },
                        admitted,
                    )
                }
            };

        let prepared = match preflight_claim_and_stage_multi_package_batch(
            &store,
            op,
            &owner,
            after_lock_digest,
            &admitted_workflows,
            Some(&context.transaction_id),
        ) {
            Ok(prepared) => prepared,
            Err(WorkflowCatalogError::WorkflowIdClaimed { claim }) => {
                let cleaned = resolve_orphan_claim_outside_tx(
                    &store,
                    &claim,
                    Some((&context.canonical_store_root, guard)),
                )?;
                if !cleaned {
                    return Err(WorkflowCatalogError::WorkflowIdClaimed { claim }.to_string());
                }
                preflight_claim_and_stage_multi_package_batch(
                    &store,
                    op,
                    &owner,
                    after_lock_digest,
                    &admitted_workflows,
                    Some(&context.transaction_id),
                )
                .map_err(|e| e.to_string())?
            }
            Err(err) => return Err(err.to_string()),
        };

        Ok(Some(DbSyncIntent {
            sync_tx_id: prepared.sync_tx_id,
            target_db_authority_id: prepared.target_db_authority_id,
            target_db_path: canonical_db_path,
            intent_digest: prepared.intent_digest,
            store_scope: self.scope.as_str().to_owned(),
            canonical_store_root: store_root_str,
            after_lock_digest: after_lock_digest.to_owned(),
        }))
    }

    fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String> {
        let binding = Self::binding(intent);
        verify_recovery_authority_non_mutating(&self.db_path, &binding)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn on_roll_forward(&self, intent: &DbSyncIntent) -> Result<(), String> {
        let binding = Self::binding(intent);
        replay_staged_sync_batch(
            &self.db_path,
            &binding,
            &intent.sync_tx_id,
            &intent.intent_digest,
        )
        .map(|_| ())
        .map_err(|e| e.to_string())
    }

    fn on_roll_back(&self, intent: &DbSyncIntent) -> Result<(), String> {
        let binding = Self::binding(intent);
        rollback_staged_sync_batch(&self.db_path, &binding, &intent.sync_tx_id)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    fn on_clean_store_startup(&self, canonical_store_root: &Path) -> Result<(), String> {
        if !self.db_path.exists() {
            return Ok(());
        }
        let db = noko_store_sqlite::schema::open_db_file(&self.db_path)
            .map_err(|e| format!("open configured database for startup claim cleanup: {e}"))?;
        let store = SqliteStore::from_database(db);
        let root_str = canonical_store_root.to_string_lossy();
        cleanup_orphaned_claims_for_store(&store, self.scope, &root_str)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
}

fn normalize_lock_digest(raw: &str) -> &str {
    raw.strip_prefix("sha256:").unwrap_or(raw)
}

fn parent_err(msg: impl Into<String>) -> BundleError {
    BundleError::Shared(noko_registry::bundle::noderef::NodeRefError::Source(
        msg.into(),
    ))
}

/// Resolve an external `extends` parent workflow from SQLite during `Preparing` under the
/// D39 §5.2.1 deadlock-free lock hierarchy:
/// - User-owned dependency: read directly with zero package guards.
/// - Same-store dependency: reuse the ALREADY-HELD `StoreGuard::exclusive` (never `StoreGuard::shared`).
/// - Cross-store dependency: acquire non-blocking `StoreGuard::try_shared` (fail closed on `WouldBlock` or pending journal).
pub(crate) fn resolve_parent_under_held_guard(
    store: &SqliteStore,
    visibility: &CallerVisibility,
    parent_id: &str,
    held_guard: &StoreGuard,
    held_store_root: &Path,
    held_before_lock_digest: Option<&str>,
) -> Result<BundleSource, BundleError> {
    let record = lookup_visible_workflow(store, parent_id, visibility)
        .map_err(|e| parent_err(e.to_string()))?
        .ok_or_else(|| parent_err(format!("unknown parent workflow '{parent_id}'")))?;
    if !record.active {
        return Err(parent_err(format!(
            "parent workflow '{parent_id}' is deactivated"
        )));
    }

    if record.source_kind == WorkflowSourceKind::Package {
        let owner = record.package_owner().ok_or_else(|| {
            parent_err(format!(
                "parent workflow '{parent_id}' missing package owner"
            ))
        })?;
        let dep_root = PathBuf::from(&owner.store_root);
        if dep_root == held_store_root {
            // Same-store dependency: REUSE already-held exclusive guard (zero self-deadlock!).
            if held_guard
                .has_pending_journal()
                .map_err(|e| parent_err(e.to_string()))?
            {
                return Err(parent_err("pending package transaction in same store"));
            }
            held_guard
                .require_current_lock()
                .map_err(|e| parent_err(e.to_string()))?;
            let sync_state = read_package_sync_state(store, owner.scope, &owner.store_root)
                .map_err(|e| parent_err(e.to_string()))?
                .ok_or_else(|| {
                    parent_err(
                        "same-store dependency not synced to database; run 'noko package sync'",
                    )
                })?;
            if held_before_lock_digest.map(normalize_lock_digest)
                != Some(sync_state.lock_digest.as_str())
            {
                return Err(parent_err(
                    "same-store dependency lock digest does not match database sync state",
                ));
            }
        } else {
            // Cross-store dependency: non-blocking StoreGuard::try_shared (zero AB/BA deadlock!).
            let dep_packages = dep_root.join("packages");
            let dep_pkg_root = Root::open(&dep_packages, true, None)
                .map_err(|e| parent_err(format!("open dependency store: {e}")))?;
            let dep_guard = match StoreGuard::try_shared(dep_pkg_root) {
                Ok(g) => g,
                Err(StoreLockError::WouldBlock) => {
                    return Err(parent_err(format!(
                        "DependencyStoreBusy: cross-store dependency '{}' is locked by another writer",
                        dep_root.display()
                    )));
                }
                Err(e) => return Err(parent_err(e.to_string())),
            };
            if dep_guard
                .has_pending_journal()
                .map_err(|e| parent_err(e.to_string()))?
            {
                return Err(parent_err(format!(
                    "PendingPackageSync: cross-store dependency '{}' has a pending journal",
                    dep_root.display()
                )));
            }
            dep_guard
                .require_current_lock()
                .map_err(|e| parent_err(e.to_string()))?;
            let lock_root = lockfile_root_for(owner.scope, &dep_root);
            let lock_digest = read_selected_lock_digest(&lock_root)?;
            let sync_state = read_package_sync_state(store, owner.scope, &owner.store_root)
                .map_err(|e| parent_err(e.to_string()))?
                .ok_or_else(|| {
                    parent_err(
                        "cross-store dependency not synced to database; run 'noko package sync'",
                    )
                })?;
            if lock_digest.as_deref() != Some(sync_state.lock_digest.as_str()) {
                return Err(parent_err(
                    "cross-store dependency lock digest does not match database sync state",
                ));
            }
            drop(dep_guard);
        }
    }

    let assets = read_workflow_assets(store, &record.id, record.revision)
        .map_err(|e| parent_err(e.to_string()))?;
    crate::composition::execution::build::db_stage::bundle_source_from_db_record(
        &record.id,
        &record.definition_json,
        &record.payloads_json,
        &assets,
    )
}

fn read_selected_lock_digest(lock_root: &Path) -> Result<Option<String>, BundleError> {
    let root = Root::open(lock_root, true, None).map_err(|e| parent_err(e.to_string()))?;
    for name in noko_pkg::lockfile::LOCKFILE_NAMES {
        match root.read_file(name, 16 * 1024 * 1024) {
            Ok(bytes) => {
                use ring::digest::{Context, SHA256};
                let mut ctx = Context::new(&SHA256);
                ctx.update(&bytes);
                let digest = ctx.finish();
                let mut hex = String::with_capacity(64);
                for b in digest.as_ref() {
                    use std::fmt::Write as _;
                    let _ = write!(&mut hex, "{b:02x}");
                }
                return Ok(Some(hex));
            }
            Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
                continue;
            }
            Err(e) => return Err(parent_err(e.to_string())),
        }
    }
    Ok(None)
}

/// Safe orphan-claim recovery outside any SQLite transaction (D39 §5.2.2).
///
/// Must ONLY be called after rolling back the conflicting SQLite transaction.
/// Returns `Ok(true)` if the single orphaned `claim.claim_tx_id` was cleaned up and the caller
/// may retry once; returns `Ok(false)` if a live writer or pending journal still owns the claim.
pub fn resolve_orphan_claim_outside_tx(
    store: &SqliteStore,
    claim: &WorkflowClaim,
    held_exclusive: Option<(&Path, &StoreGuard)>,
) -> Result<bool, String> {
    let claim_root = PathBuf::from(&claim.store_root);
    let packages_dir = claim_root.join("packages");

    if !packages_dir.exists() {
        cleanup_single_orphaned_claim(store, &claim.claim_tx_id).map_err(|e| e.to_string())?;
        return Ok(true);
    }

    if let Some((held_root, held_guard)) = held_exclusive
        && held_root == claim_root
    {
        if held_guard
            .has_pending_journal()
            .map_err(|e| e.to_string())?
        {
            return Ok(false);
        }
        cleanup_single_orphaned_claim(store, &claim.claim_tx_id).map_err(|e| e.to_string())?;
        return Ok(true);
    }

    let root = Root::open(&packages_dir, true, None).map_err(|e| e.to_string())?;
    let guard = match StoreGuard::try_shared(root) {
        Ok(g) => g,
        Err(StoreLockError::WouldBlock) => return Ok(false),
        Err(e) => return Err(e.to_string()),
    };
    if guard.has_pending_journal().map_err(|e| e.to_string())? {
        return Ok(false);
    }
    cleanup_single_orphaned_claim(store, &claim.claim_tx_id).map_err(|e| e.to_string())?;
    drop(guard);
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_store_sqlite::workflows::{AdmittedWorkflow, WorkflowAsset};

    #[test]
    fn same_store_dependency_reuses_held_guard_and_cross_store_contention_fails_closed() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let db_path = root.join("db/noko.sqlite");
        noko_fsafe::ensure_private_dir(db_path.parent().unwrap(), &Default::default()).unwrap();
        let store =
            SqliteStore::from_database(noko_store_sqlite::schema::open_db_file(&db_path).unwrap());

        // Set up store A (same store) and store B (cross store).
        let store_a = root.join("store-a/.noko");
        let store_b = root.join("store-b/.noko");
        std::fs::create_dir_all(store_a.join("packages")).unwrap();
        std::fs::create_dir_all(store_b.join("packages")).unwrap();
        let lock_bytes = b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}\n";
        std::fs::write(root.join("store-a/noko-lock.json"), lock_bytes).unwrap();
        std::fs::write(root.join("store-b/noko-lock.json"), lock_bytes).unwrap();
        let lock_digest = read_selected_lock_digest(&root.join("store-a"))
            .unwrap()
            .unwrap();

        // Seed parent workflows in DB for both store A and store B.
        let catalog = PluginCatalog::default();
        let vctx = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let parent_def = |id: &str| {
            serde_json::json!({
                "id": id,
                "nodes": [{"id": "n1", "kind": "agent"}],
                "steps": [{"id": "s1", "nodeId": "n1"}]
            })
            .to_string()
        };
        let wf_a: AdmittedWorkflow =
            noko_store_sqlite::workflows::admit_workflow(&parent_def("parent-a"), "{}", &[], &vctx)
                .unwrap();
        let wf_b: AdmittedWorkflow =
            noko_store_sqlite::workflows::admit_workflow(&parent_def("parent-b"), "{}", &[], &vctx)
                .unwrap();
        let owner_a = PackageOwner {
            scope: PackageScope::Project,
            store_root: store_a.to_string_lossy().into_owned(),
            package_name: "pkg-a".into(),
            package_version: Some("1.0.0".into()),
        };
        let owner_b = PackageOwner {
            scope: PackageScope::User,
            store_root: store_b.to_string_lossy().into_owned(),
            package_name: "pkg-b".into(),
            package_version: Some("1.0.0".into()),
        };
        let batch_a = noko_store_sqlite::workflows::preflight_claim_and_stage_batch(
            &store,
            PackageSyncOperation::Install { overwrite: false },
            &owner_a,
            &lock_digest,
            &[wf_a],
            Some("tx-a"),
        )
        .unwrap();
        let binding = RecoveryAuthorityBinding {
            target_db_authority_id: batch_a.target_db_authority_id.clone(),
            target_db_path: db_path.clone(),
        };
        replay_staged_sync_batch(&db_path, &binding, "tx-a", &batch_a.intent_digest).unwrap();

        let batch_b = noko_store_sqlite::workflows::preflight_claim_and_stage_batch(
            &store,
            PackageSyncOperation::Install { overwrite: false },
            &owner_b,
            &lock_digest,
            &[wf_b],
            Some("tx-b"),
        )
        .unwrap();
        replay_staged_sync_batch(&db_path, &binding, "tx-b", &batch_b.intent_digest).unwrap();

        // Hold exclusive guard on store A -> same-store resolution succeeds without deadlocking!
        let guard_a =
            StoreGuard::exclusive(Root::open(&store_a.join("packages"), true, None).unwrap())
                .unwrap();
        let visibility = CallerVisibility {
            project_store_root: Some(store_a.to_string_lossy().into_owned()),
            requested_scope: None,
        };
        assert!(
            resolve_parent_under_held_guard(
                &store,
                &visibility,
                "parent-a",
                &guard_a,
                &store_a,
                Some(&lock_digest),
            )
            .is_ok()
        );

        // Hold exclusive guard on store B -> cross-store resolution fails closed immediately (WouldBlock)!
        let _guard_b =
            StoreGuard::exclusive(Root::open(&store_b.join("packages"), true, None).unwrap())
                .unwrap();
        let err = resolve_parent_under_held_guard(
            &store,
            &visibility,
            "parent-b",
            &guard_a,
            &store_a,
            Some(&lock_digest),
        )
        .err()
        .expect("expected cross-store contention error");
        assert!(
            err.to_string().contains("DependencyStoreBusy"),
            "unexpected error: {err}"
        );
        let _ = WorkflowAsset::dir("unused");
    }
}
