//! Journal-bound package-to-DB sync, non-mutating 3-stage recovery authority gate,
//! orphan claim cleanup, and idempotent `package sync` reconciliation (D39 §5.2–§5.3).
#![forbid(unsafe_code)]

use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};

use noko_sqlitex::turso::{Connection, OptionalExtension, params};
use ring::digest::{Context, SHA256};
use rustix::fs::{AtFlags, FileType, Mode, OFlags};

use crate::{SqliteStore, policy::CURRENT_GENERATION};

use super::{
    admission::{
        generate_uuid_v4, is_compact_json, is_hex64, valid_workflow_id, validate_and_sort_assets,
        validate_package_owner,
    },
    claims::{
        check_not_claimed_in_tx, db_err, read_catalog_authority_in_conn,
        read_workflow_assets_in_conn, read_workflow_row_in_conn, run_immediate,
        write_workflow_assets_in_conn,
    },
    types::{
        AdmittedWorkflow, AuthorityMismatchDetails, PackageOwner, PackageScope,
        PackageSyncOperation, PreparedSyncBatch, RecoveryAuthorityBinding, StagedSyncBatch,
        StagedSyncWorkflow, WorkflowAsset, WorkflowCatalogError,
    },
};

pub use super::sync_reconcile::{
    cleanup_orphaned_claims_for_store, cleanup_single_orphaned_claim, read_package_sync_state,
    read_package_sync_state_in_conn, reconcile_verified_store_sync,
};

fn encode_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

/// Compute the canonical lowercase 64-hex `intent_digest` over `(batch_json, staged_assets)`.
#[must_use]
pub fn compute_intent_digest(
    batch_json: &str,
    staged_assets: &[(String, WorkflowAsset)],
) -> String {
    let mut sorted: Vec<(&str, &WorkflowAsset)> = staged_assets
        .iter()
        .map(|(wf_id, asset)| (wf_id.as_str(), asset))
        .collect();
    sorted.sort_by(|(wf_a, a), (wf_b, b)| {
        wf_a.cmp(wf_b)
            .then_with(|| a.relative_path.cmp(&b.relative_path))
    });
    let mut ctx = Context::new(&SHA256);
    ctx.update(batch_json.as_bytes());
    ctx.update(b"\0");
    for (wf_id, asset) in sorted {
        ctx.update(wf_id.as_bytes());
        ctx.update(b"\0");
        ctx.update(asset.relative_path.as_bytes());
        ctx.update(b"\0");
        ctx.update(asset.kind.as_str().as_bytes());
        ctx.update(b"\0");
        ctx.update(if asset.is_executable { b"1" } else { b"0" });
        ctx.update(b"\0");
        if let Some(sha) = &asset.sha256 {
            ctx.update(sha.as_bytes());
        }
        ctx.update(b"\n");
    }
    encode_hex(ctx.finish().as_ref())
}

fn owned_workflow_ids_in_conn(
    conn: &Connection,
    scope: PackageScope,
    store_root: &str,
    package_name: &str,
) -> Result<Vec<String>, WorkflowCatalogError> {
    let mut stmt = conn
        .prepare(
            "SELECT id FROM workflows
             WHERE source_kind = 'package'
               AND source_scope = ?1
               AND source_store_root = ?2
               AND source_package = ?3
             ORDER BY id ASC",
        )
        .map_err(db_err)?;
    stmt.query_map(params![scope.as_str(), store_root, package_name], |row| {
        row.get::<_, String>(0)
    })
    .map_err(db_err)?
    .collect::<Result<Vec<_>, _>>()
    .map_err(db_err)
}

/// Phase `Preparing` preflight: runs operation-specific ownership checks, inserts
/// `workflow_id_claims`, and stages the exact pre-admitted write set into
/// `staged_sync_batches` / `staged_sync_assets` inside ONE `BEGIN IMMEDIATE` transaction.
pub fn preflight_claim_and_stage_batch(
    store: &SqliteStore,
    operation: PackageSyncOperation,
    owner: &PackageOwner,
    after_lock_digest: &str,
    admitted_workflows: &[AdmittedWorkflow],
    sync_tx_id: Option<&str>,
) -> Result<PreparedSyncBatch, WorkflowCatalogError> {
    let owned: Vec<(PackageOwner, AdmittedWorkflow)> = admitted_workflows
        .iter()
        .cloned()
        .map(|wf| (owner.clone(), wf))
        .collect();
    preflight_claim_and_stage_multi_package_batch(
        store,
        operation,
        owner,
        after_lock_digest,
        &owned,
        sync_tx_id,
    )
}

/// Phase `Preparing` preflight for multi-package transactions (e.g., installing or updating a
/// package together with its transitive dependencies), preserving each workflow's true owning
/// [`PackageOwner`] while keeping `primary_owner` as the batch envelope key.
pub fn preflight_claim_and_stage_multi_package_batch(
    store: &SqliteStore,
    operation: PackageSyncOperation,
    primary_owner: &PackageOwner,
    after_lock_digest: &str,
    admitted_workflows: &[(PackageOwner, AdmittedWorkflow)],
    sync_tx_id: Option<&str>,
) -> Result<PreparedSyncBatch, WorkflowCatalogError> {
    let owner = primary_owner;
    validate_package_owner(owner)?;
    if !is_hex64(after_lock_digest) {
        return Err(WorkflowCatalogError::InvalidJson(
            "after_lock_digest must be 64 lowercase hex characters".into(),
        ));
    }
    let tx_id = match sync_tx_id {
        Some(id) if !id.is_empty() => id.to_owned(),
        Some(_) => {
            return Err(WorkflowCatalogError::InvalidJson(
                "sync_tx_id must be non-empty".into(),
            ));
        }
        None => generate_uuid_v4()?,
    };

    let mut incoming_ids = BTreeSet::new();
    let mut normalized_workflows = Vec::with_capacity(admitted_workflows.len());
    if operation != PackageSyncOperation::Remove {
        for (wf_owner, wf) in admitted_workflows {
            validate_package_owner(wf_owner)?;
            if !valid_workflow_id(&wf.id) {
                return Err(WorkflowCatalogError::InvalidWorkflowId(wf.id.clone()));
            }
            if !incoming_ids.insert(wf.id.clone()) {
                return Err(WorkflowCatalogError::WorkflowAlreadyExists { id: wf.id.clone() });
            }
            if !is_compact_json(&wf.definition_json) {
                return Err(WorkflowCatalogError::NotCompactJson(
                    "definition_json must be compact JSON".into(),
                ));
            }
            if !is_compact_json(&wf.payloads_json) {
                return Err(WorkflowCatalogError::NotCompactJson(
                    "payloads_json must be compact JSON".into(),
                ));
            }
            if !is_hex64(&wf.digest) {
                return Err(WorkflowCatalogError::InvalidJson(
                    "workflow digest must be 64 lowercase hex characters".into(),
                ));
            }
            let sorted_assets = validate_and_sort_assets(&wf.assets)?;
            normalized_workflows.push((wf_owner, wf, sorted_assets));
        }
    }

    run_immediate(store, |tx| {
        let conn = tx.connection();
        let target_db_authority_id = read_catalog_authority_in_conn(conn)?;
        let mut upserts = Vec::new();
        let mut deletes = Vec::new();
        let mut staged_assets: Vec<(String, WorkflowAsset)> = Vec::new();
        let mut claim_ids = BTreeSet::new();

        match operation {
            PackageSyncOperation::Install { overwrite } => {
                for (wf_owner, wf, assets) in &normalized_workflows {
                    check_not_claimed_in_tx(tx, &wf.id)?;
                    if let Some(existing) = read_workflow_row_in_conn(conn, &wf.id)? {
                        match existing.package_owner() {
                            None => {
                                return Err(WorkflowCatalogError::OwnershipConflict {
                                    id: wf.id.clone(),
                                    reason: "workflow is user-owned".into(),
                                });
                            }
                            Some(existing_owner) if !existing_owner.same_identity(wf_owner) => {
                                return Err(WorkflowCatalogError::PackageWorkflowConflict {
                                    id: wf.id.clone(),
                                    existing_owner: Box::new(existing_owner),
                                });
                            }
                            Some(_) if !overwrite => {
                                return Err(WorkflowCatalogError::WorkflowAlreadyExists {
                                    id: wf.id.clone(),
                                });
                            }
                            Some(_) => {}
                        }
                    }
                    claim_ids.insert(wf.id.clone());
                    upserts.push(StagedSyncWorkflow {
                        id: wf.id.clone(),
                        definition_json: wf.definition_json.clone(),
                        payloads_json: wf.payloads_json.clone(),
                        digest: wf.digest.clone(),
                        owner: (*wf_owner).clone(),
                    });
                    for asset in assets {
                        staged_assets.push((wf.id.clone(), asset.clone()));
                    }
                }
            }
            PackageSyncOperation::Update => {
                for (wf_owner, wf, assets) in &normalized_workflows {
                    check_not_claimed_in_tx(tx, &wf.id)?;
                    if let Some(existing) = read_workflow_row_in_conn(conn, &wf.id)? {
                        match existing.package_owner() {
                            None => {
                                return Err(WorkflowCatalogError::OwnershipConflict {
                                    id: wf.id.clone(),
                                    reason: "workflow is user-owned".into(),
                                });
                            }
                            Some(existing_owner) if !existing_owner.same_identity(wf_owner) => {
                                return Err(WorkflowCatalogError::PackageWorkflowConflict {
                                    id: wf.id.clone(),
                                    existing_owner: Box::new(existing_owner),
                                });
                            }
                            Some(_) => {}
                        }
                    }
                    claim_ids.insert(wf.id.clone());
                    upserts.push(StagedSyncWorkflow {
                        id: wf.id.clone(),
                        definition_json: wf.definition_json.clone(),
                        payloads_json: wf.payloads_json.clone(),
                        digest: wf.digest.clone(),
                        owner: (*wf_owner).clone(),
                    });
                    for asset in assets {
                        staged_assets.push((wf.id.clone(), asset.clone()));
                    }
                }
                let existing_owned = owned_workflow_ids_in_conn(
                    conn,
                    owner.scope,
                    &owner.store_root,
                    &owner.package_name,
                )?;
                for stale_id in existing_owned {
                    if !incoming_ids.contains(&stale_id) {
                        check_not_claimed_in_tx(tx, &stale_id)?;
                        claim_ids.insert(stale_id.clone());
                        deletes.push(stale_id);
                    }
                }
            }
            PackageSyncOperation::Remove => {
                let existing_owned = owned_workflow_ids_in_conn(
                    conn,
                    owner.scope,
                    &owner.store_root,
                    &owner.package_name,
                )?;
                for owned_id in existing_owned {
                    check_not_claimed_in_tx(tx, &owned_id)?;
                    claim_ids.insert(owned_id.clone());
                    deletes.push(owned_id);
                }
            }
        }

        for wf_id in &claim_ids {
            conn.execute(
                "INSERT INTO workflow_id_claims(
                    workflow_id, claim_tx_id, source_scope, store_root, package_name, created_at
                 ) VALUES(?1, ?2, ?3, ?4, ?5, strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
                params![
                    wf_id,
                    tx_id,
                    owner.scope.as_str(),
                    owner.store_root,
                    owner.package_name,
                ],
            )
            .map_err(db_err)?;
        }

        let batch = StagedSyncBatch {
            sync_tx_id: tx_id.clone(),
            store_scope: owner.scope,
            store_root: owner.store_root.clone(),
            package_name: owner.package_name.clone(),
            after_lock_digest: after_lock_digest.to_owned(),
            upserts,
            deletes,
        };
        let batch_json = serde_json::to_string(&batch)
            .map_err(|e| WorkflowCatalogError::InvalidJson(format!("staged batch json: {e}")))?;
        let intent_digest = compute_intent_digest(&batch_json, &staged_assets);

        conn.execute(
            "INSERT INTO staged_sync_batches(
                sync_tx_id, store_scope, store_root, intent_digest, batch_json, created_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
            params![
                tx_id,
                owner.scope.as_str(),
                owner.store_root,
                intent_digest,
                batch_json,
            ],
        )
        .map_err(db_err)?;

        for (wf_id, asset) in &staged_assets {
            conn.execute(
                "INSERT INTO staged_sync_assets(
                    sync_tx_id, workflow_id, relative_path, asset_kind, is_executable, sha256, content
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    tx_id,
                    wf_id,
                    asset.relative_path,
                    asset.kind.as_str(),
                    i64::from(asset.is_executable),
                    asset.sha256,
                    asset.content,
                ],
            )
            .map_err(db_err)?;
        }

        Ok(PreparedSyncBatch {
            sync_tx_id: tx_id,
            target_db_authority_id,
            intent_digest,
            batch,
        })
    })
}

fn authority_mismatch(
    binding: &RecoveryAuthorityBinding,
    actual_authority_id: Option<String>,
    actual_db_path: PathBuf,
    reason: impl Into<String>,
) -> WorkflowCatalogError {
    WorkflowCatalogError::DatabaseAuthorityMismatch(Box::new(AuthorityMismatchDetails {
        expected_authority_id: binding.target_db_authority_id.clone(),
        expected_db_path: binding.target_db_path.clone(),
        actual_authority_id,
        actual_db_path,
        reason: reason.into(),
    }))
}

/// Non-mutating Stage 1 + Stage 2 recovery authority & canonical path verification gate (D39 §5.2.3).
///
/// Performs ZERO directory creation, ZERO file creation, ZERO sidecar creation, ZERO WAL switch,
/// and ZERO schema migration. Returns the pinned main-file `(dev, ino)` for Stage 3.
pub fn verify_recovery_authority_non_mutating(
    cfg_db: &Path,
    binding: &RecoveryAuthorityBinding,
) -> Result<(u64, u64), WorkflowCatalogError> {
    if !cfg_db.is_absolute() {
        return Err(authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            "configured database path is not absolute",
        ));
    }
    let Some(parent) = cfg_db.parent() else {
        return Err(authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            "configured database parent is missing",
        ));
    };
    let Some(file_name) = cfg_db.file_name().and_then(|s| s.to_str()) else {
        return Err(authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            "configured database filename is invalid",
        ));
    };

    // Stage 1: pre-open canonical path match on existing regular single-link file (zero creation).
    let canonical_parent = std::fs::canonicalize(parent).map_err(|e| {
        authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            format!("configured database parent does not exist: {e}"),
        )
    })?;
    let canonical_cfg_path = canonical_parent.join(file_name);
    let dir_fd = rustix::fs::open(
        &canonical_parent,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .map_err(|e| {
        authority_mismatch(
            binding,
            None,
            canonical_cfg_path.clone(),
            format!("cannot inspect configured database directory: {e}"),
        )
    })?;
    let stat = rustix::fs::statat(&dir_fd, file_name, AtFlags::SYMLINK_NOFOLLOW).map_err(|e| {
        authority_mismatch(
            binding,
            None,
            canonical_cfg_path.clone(),
            format!("configured database file is absent or inaccessible: {e}"),
        )
    })?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile || stat.st_nlink != 1 {
        return Err(authority_mismatch(
            binding,
            None,
            canonical_cfg_path,
            "configured database is not a regular single-link file",
        ));
    }
    if canonical_cfg_path != binding.target_db_path {
        return Err(authority_mismatch(
            binding,
            None,
            canonical_cfg_path,
            "configured database canonical path does not match journal target_db_path",
        ));
    }

    // Stage 2: strictly non-mutating read-only admission checking gen-15 & authority_id.
    let ro = crate::schema::open_db_file_strict_read_only(cfg_db).map_err(|e| {
        authority_mismatch(
            binding,
            None,
            canonical_cfg_path.clone(),
            format!("strict read-only open failed: {e}"),
        )
    })?;
    let dev_ino = ro.main_dev_ino().ok_or_else(|| {
        authority_mismatch(
            binding,
            None,
            canonical_cfg_path.clone(),
            "missing pinned main database identity",
        )
    })?;
    let user_version = ro.user_version().map_err(|e| {
        authority_mismatch(
            binding,
            None,
            canonical_cfg_path.clone(),
            format!("failed reading PRAGMA user_version: {e}"),
        )
    })?;
    if user_version != CURRENT_GENERATION {
        return Err(authority_mismatch(
            binding,
            None,
            canonical_cfg_path,
            format!(
                "configured database schema generation is {user_version}, expected {CURRENT_GENERATION}"
            ),
        ));
    }
    let has_authority_table: bool = ro
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'catalog_authority')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(|e| {
            authority_mismatch(
                binding,
                None,
                canonical_cfg_path.clone(),
                format!("failed checking catalog_authority table: {e}"),
            )
        })?;
    if !has_authority_table {
        return Err(authority_mismatch(
            binding,
            None,
            canonical_cfg_path,
            "catalog_authority table is absent",
        ));
    }
    let actual_authority: Option<String> = ro
        .connection()
        .query_row(
            "SELECT authority_id FROM catalog_authority WHERE id = 1",
            [],
            |row| row.get(0),
        )
        .optional()
        .map_err(|e| {
            authority_mismatch(
                binding,
                None,
                canonical_cfg_path.clone(),
                format!("failed reading catalog_authority: {e}"),
            )
        })?;
    if actual_authority.as_deref() != Some(binding.target_db_authority_id.as_str()) {
        return Err(authority_mismatch(
            binding,
            actual_authority,
            canonical_cfg_path,
            "catalog_authority.authority_id does not match journal target_db_authority_id",
        ));
    }
    Ok(dev_ino)
}

fn load_staged_assets_in_conn(
    conn: &Connection,
    sync_tx_id: &str,
) -> Result<Vec<(String, WorkflowAsset)>, WorkflowCatalogError> {
    let mut stmt = conn
        .prepare(
            "SELECT workflow_id, relative_path, asset_kind, is_executable, sha256, content
             FROM staged_sync_assets
             WHERE sync_tx_id = ?1
             ORDER BY workflow_id ASC, relative_path ASC",
        )
        .map_err(db_err)?;
    stmt.query_map(params![sync_tx_id], |row| {
        let wf_id: String = row.get(0)?;
        let kind_raw: String = row.get(2)?;
        let is_exec_raw: i64 = row.get(3)?;
        let kind = super::types::AssetKind::parse(&kind_raw).ok_or_else(|| {
            noko_sqlitex::turso::SqlitexError::FromSqlConversionFailure(format!(
                "invalid asset_kind '{kind_raw}'"
            ))
        })?;
        Ok((
            wf_id,
            WorkflowAsset {
                relative_path: row.get(1)?,
                kind,
                is_executable: is_exec_raw != 0,
                sha256: row.get(4)?,
                content: row.get(5)?,
            },
        ))
    })
    .map_err(db_err)?
    .collect::<Result<Vec<_>, _>>()
    .map_err(db_err)
}

pub(super) fn upsert_package_workflow_in_conn(
    conn: &Connection,
    wf: &StagedSyncWorkflow,
    assets: &[WorkflowAsset],
) -> Result<bool, WorkflowCatalogError> {
    if let Some(existing) = read_workflow_row_in_conn(conn, &wf.id)? {
        match existing.package_owner() {
            None => {
                return Err(WorkflowCatalogError::OwnershipConflict {
                    id: wf.id.clone(),
                    reason: "workflow is user-owned".into(),
                });
            }
            Some(existing_owner) if !existing_owner.same_identity(&wf.owner) => {
                return Err(WorkflowCatalogError::PackageWorkflowConflict {
                    id: wf.id.clone(),
                    existing_owner: Box::new(existing_owner),
                });
            }
            Some(existing_owner) => {
                let existing_assets =
                    read_workflow_assets_in_conn(conn, &wf.id, existing.revision)?;
                if existing.digest == wf.digest
                    && existing.definition_json == wf.definition_json
                    && existing.payloads_json == wf.payloads_json
                    && existing_owner.package_version == wf.owner.package_version
                    && existing_assets == assets
                {
                    return Ok(false);
                }
                let next_rev = existing
                    .revision
                    .checked_add(1)
                    .ok_or_else(|| db_err("workflow revision overflow"))?;
                conn.execute(
                    "UPDATE workflows
                     SET definition_json = ?2, payloads_json = ?3, digest = ?4,
                         source_package_version = ?5, revision = ?6,
                         updated_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
                     WHERE id = ?1
                       AND source_kind = 'package'
                       AND source_scope = ?7
                       AND source_store_root = ?8
                       AND source_package = ?9",
                    params![
                        wf.id,
                        wf.definition_json,
                        wf.payloads_json,
                        wf.digest,
                        wf.owner.package_version,
                        next_rev,
                        wf.owner.scope.as_str(),
                        wf.owner.store_root,
                        wf.owner.package_name,
                    ],
                )
                .map_err(db_err)?;
                write_workflow_assets_in_conn(conn, &wf.id, next_rev, assets)?;
                return Ok(true);
            }
        }
    }

    conn.execute(
        "INSERT INTO workflows(
            id, definition_json, payloads_json, digest,
            source_kind, source_scope, source_store_root, source_package, source_package_version,
            active, revision, created_at, updated_at
         ) VALUES(
            ?1, ?2, ?3, ?4,
            'package', ?5, ?6, ?7, ?8,
            1, 1,
            strftime('%Y-%m-%dT%H:%M:%fZ','now'),
            strftime('%Y-%m-%dT%H:%M:%fZ','now')
         )",
        params![
            wf.id,
            wf.definition_json,
            wf.payloads_json,
            wf.digest,
            wf.owner.scope.as_str(),
            wf.owner.store_root,
            wf.owner.package_name,
            wf.owner.package_version,
        ],
    )
    .map_err(db_err)?;
    write_workflow_assets_in_conn(conn, &wf.id, 1, assets)?;
    Ok(true)
}

/// Replay/promote a staged sync batch onto Database A (D39 §5.2.3).
///
/// Executes Stage 1+2 non-mutating authority verification, Stage 3 no-create/no-migrate open,
/// in-transaction `authority_id` recheck, exact-intent `(last_sync_tx_id, last_intent_digest)`
/// idempotence suppression, verbatim promotion, and claim/staged cleanup.
/// Returns `Ok(true)` if applied, `Ok(false)` if already committed (exact-intent suppression).
pub fn replay_staged_sync_batch(
    cfg_db: &Path,
    binding: &RecoveryAuthorityBinding,
    sync_tx_id: &str,
    expected_intent_digest: &str,
) -> Result<bool, WorkflowCatalogError> {
    let dev_ino = verify_recovery_authority_non_mutating(cfg_db, binding)?;
    let db = crate::schema::open_existing_gen15_db_file(cfg_db, dev_ino).map_err(|e| {
        authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            format!("Stage 3 open_existing_gen15_db_file failed: {e}"),
        )
    })?;
    let store = SqliteStore::from_database(db);
    run_immediate(&store, |tx| {
        let conn = tx.connection();
        let actual_authority = read_catalog_authority_in_conn(conn)?;
        if actual_authority != binding.target_db_authority_id {
            return Err(authority_mismatch(
                binding,
                Some(actual_authority),
                cfg_db.to_path_buf(),
                "in-transaction catalog_authority mismatch",
            ));
        }

        let already_committed: bool = conn
            .query_row(
                "SELECT EXISTS(
                    SELECT 1 FROM package_sync_state
                    WHERE last_sync_tx_id = ?1 AND last_intent_digest = ?2
                 )",
                params![sync_tx_id, expected_intent_digest],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            )
            .map_err(db_err)?;
        if already_committed {
            conn.execute(
                "DELETE FROM workflow_id_claims WHERE claim_tx_id = ?1",
                params![sync_tx_id],
            )
            .map_err(db_err)?;
            conn.execute(
                "DELETE FROM staged_sync_batches WHERE sync_tx_id = ?1",
                params![sync_tx_id],
            )
            .map_err(db_err)?;
            return Ok(false);
        }

        let staged_row: Option<(String, String, String, String)> = conn
            .query_row(
                "SELECT store_scope, store_root, intent_digest, batch_json
                 FROM staged_sync_batches WHERE sync_tx_id = ?1",
                params![sync_tx_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional()
            .map_err(db_err)?;
        let Some((_scope_raw, _store_root, stored_digest, batch_json)) = staged_row else {
            return Err(WorkflowCatalogError::StagedBatchMissing {
                sync_tx_id: sync_tx_id.to_owned(),
            });
        };

        let staged_assets = load_staged_assets_in_conn(conn, sync_tx_id)?;
        let actual_digest = compute_intent_digest(&batch_json, &staged_assets);
        if stored_digest != expected_intent_digest || actual_digest != expected_intent_digest {
            return Err(WorkflowCatalogError::StagedBatchDigestMismatch {
                sync_tx_id: sync_tx_id.to_owned(),
                expected: expected_intent_digest.to_owned(),
                actual: actual_digest,
            });
        }

        let batch: StagedSyncBatch = serde_json::from_str(&batch_json)
            .map_err(|e| WorkflowCatalogError::InvalidJson(format!("staged batch decode: {e}")))?;

        let mut assets_by_wf: BTreeMap<String, Vec<WorkflowAsset>> = BTreeMap::new();
        for (wf_id, asset) in staged_assets {
            assets_by_wf.entry(wf_id).or_default().push(asset);
        }

        for wf in &batch.upserts {
            let assets = assets_by_wf.get(&wf.id).map_or(&[][..], Vec::as_slice);
            upsert_package_workflow_in_conn(conn, wf, assets)?;
        }

        for del_id in &batch.deletes {
            conn.execute(
                "DELETE FROM workflows
                 WHERE id = ?1
                   AND source_kind = 'package'
                   AND source_scope = ?2
                   AND source_store_root = ?3
                   AND source_package = ?4",
                params![
                    del_id,
                    batch.store_scope.as_str(),
                    batch.store_root,
                    batch.package_name,
                ],
            )
            .map_err(db_err)?;
        }

        conn.execute(
            "INSERT INTO package_sync_state(
                store_scope, store_root, lock_digest, last_sync_tx_id, last_intent_digest, synced_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, strftime('%Y-%m-%dT%H:%M:%fZ','now'))
             ON CONFLICT(store_scope, store_root) DO UPDATE SET
                lock_digest = excluded.lock_digest,
                last_sync_tx_id = excluded.last_sync_tx_id,
                last_intent_digest = excluded.last_intent_digest,
                synced_at = excluded.synced_at",
            params![
                batch.store_scope.as_str(),
                batch.store_root,
                batch.after_lock_digest,
                sync_tx_id,
                expected_intent_digest,
            ],
        )
        .map_err(db_err)?;

        conn.execute(
            "DELETE FROM workflow_id_claims WHERE claim_tx_id = ?1",
            params![sync_tx_id],
        )
        .map_err(db_err)?;
        conn.execute(
            "DELETE FROM staged_sync_batches WHERE sync_tx_id = ?1",
            params![sync_tx_id],
        )
        .map_err(db_err)?;
        Ok(true)
    })
}

/// Roll back a staged sync batch on Database A after Stage 1+2+3 authority verification (D39 §5.2.3).
pub fn rollback_staged_sync_batch(
    cfg_db: &Path,
    binding: &RecoveryAuthorityBinding,
    sync_tx_id: &str,
) -> Result<(), WorkflowCatalogError> {
    let dev_ino = verify_recovery_authority_non_mutating(cfg_db, binding)?;
    let db = crate::schema::open_existing_gen15_db_file(cfg_db, dev_ino).map_err(|e| {
        authority_mismatch(
            binding,
            None,
            cfg_db.to_path_buf(),
            format!("Stage 3 open_existing_gen15_db_file failed: {e}"),
        )
    })?;
    let store = SqliteStore::from_database(db);
    run_immediate(&store, |tx| {
        let conn = tx.connection();
        let actual_authority = read_catalog_authority_in_conn(conn)?;
        if actual_authority != binding.target_db_authority_id {
            return Err(authority_mismatch(
                binding,
                Some(actual_authority),
                cfg_db.to_path_buf(),
                "in-transaction catalog_authority mismatch",
            ));
        }
        conn.execute(
            "DELETE FROM workflow_id_claims WHERE claim_tx_id = ?1",
            params![sync_tx_id],
        )
        .map_err(db_err)?;
        conn.execute(
            "DELETE FROM staged_sync_batches WHERE sync_tx_id = ?1",
            params![sync_tx_id],
        )
        .map_err(db_err)?;
        Ok(())
    })
}
