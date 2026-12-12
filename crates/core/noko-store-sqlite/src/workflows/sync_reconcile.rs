//! Orphan claim cleanup, `package_sync_state` reads, and idempotent `package sync` reconciliation.
#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use rusqlite::{Connection, OptionalExtension, params};

use crate::SqliteStore;

use super::{
    admission::{
        generate_uuid_v4, is_compact_json, is_hex64, sha256_hex, valid_workflow_id,
        validate_and_sort_assets, validate_package_owner, validate_store_root,
    },
    claims::{check_not_claimed_in_tx, db_err, read_workflow_row_in_conn, run_immediate, run_read},
    sync::upsert_package_workflow_in_conn,
    types::{
        AdmittedWorkflow, PackageOwner, PackageScope, PackageSyncState, ReconcileSyncSummary,
        StagedSyncWorkflow, WorkflowAsset, WorkflowCatalogError,
    },
};

/// Delete all pre-journal orphaned claims and staged batches for `(scope, store_root)`.
///
/// Caller MUST already hold `StoreGuard::exclusive` on `<store_root>/packages` and
/// confirm `.pkg-txn.json` is absent.
pub fn cleanup_orphaned_claims_for_store(
    store: &SqliteStore,
    scope: PackageScope,
    store_root: &str,
) -> Result<usize, WorkflowCatalogError> {
    validate_store_root(store_root)?;
    run_immediate(store, |tx| {
        let conn = tx.connection();
        let removed_claims = conn
            .execute(
                "DELETE FROM workflow_id_claims WHERE source_scope = ?1 AND store_root = ?2",
                params![scope.as_str(), store_root],
            )
            .map_err(db_err)?;
        conn.execute(
            "DELETE FROM staged_sync_batches WHERE store_scope = ?1 AND store_root = ?2",
            params![scope.as_str(), store_root],
        )
        .map_err(db_err)?;
        Ok(removed_claims)
    })
}

/// Delete a single provably orphaned `claim_tx_id` from `workflow_id_claims` and `staged_sync_batches`.
///
/// Caller MUST hold `StoreGuard::try_shared` (or `exclusive`) on the claim's store and
/// confirm `.pkg-txn.json` is absent.
pub fn cleanup_single_orphaned_claim(
    store: &SqliteStore,
    claim_tx_id: &str,
) -> Result<usize, WorkflowCatalogError> {
    run_immediate(store, |tx| {
        let conn = tx.connection();
        let removed_claims = conn
            .execute(
                "DELETE FROM workflow_id_claims WHERE claim_tx_id = ?1",
                [claim_tx_id],
            )
            .map_err(db_err)?;
        conn.execute(
            "DELETE FROM staged_sync_batches WHERE sync_tx_id = ?1",
            [claim_tx_id],
        )
        .map_err(db_err)?;
        Ok(removed_claims)
    })
}

/// Read `package_sync_state` for `(scope, store_root)` on a borrowed connection.
pub fn read_package_sync_state_in_conn(
    conn: &Connection,
    scope: PackageScope,
    store_root: &str,
) -> Result<Option<PackageSyncState>, WorkflowCatalogError> {
    conn.query_row(
        "SELECT store_scope, store_root, lock_digest, last_sync_tx_id, last_intent_digest, synced_at
         FROM package_sync_state
         WHERE store_scope = ?1 AND store_root = ?2",
        params![scope.as_str(), store_root],
        |row| {
            let scope_raw: String = row.get(0)?;
            let parsed_scope = PackageScope::parse(&scope_raw).ok_or_else(|| {
                rusqlite::Error::FromSqlConversionFailure(
                    0,
                    rusqlite::types::Type::Text,
                    format!("invalid store_scope '{scope_raw}'").into(),
                )
            })?;
            Ok(PackageSyncState {
                store_scope: parsed_scope,
                store_root: row.get(1)?,
                lock_digest: row.get(2)?,
                last_sync_tx_id: row.get(3)?,
                last_intent_digest: row.get(4)?,
                synced_at: row.get(5)?,
            })
        },
    )
    .optional()
    .map_err(db_err)
}

/// Read `package_sync_state` for `(scope, store_root)`.
pub fn read_package_sync_state(
    store: &SqliteStore,
    scope: PackageScope,
    store_root: &str,
) -> Result<Option<PackageSyncState>, WorkflowCatalogError> {
    run_read(store, |tx| {
        read_package_sync_state_in_conn(tx.connection(), scope, store_root)
    })
}

/// Idempotent reconciliation for `noko package sync` (D39 §5.3).
///
/// Upserts verified workflows/assets under their exact `PackageOwner`, prunes orphaned
/// rows for `(scope, store_root)`, skips revision bumps when digest+version+assets are
/// unchanged, and stamps `package_sync_state`.
pub fn reconcile_verified_store_sync(
    store: &SqliteStore,
    scope: PackageScope,
    store_root: &str,
    lock_digest: &str,
    packages: &[(PackageOwner, Vec<AdmittedWorkflow>)],
) -> Result<ReconcileSyncSummary, WorkflowCatalogError> {
    validate_store_root(store_root)?;
    if !is_hex64(lock_digest) {
        return Err(WorkflowCatalogError::InvalidJson(
            "lock_digest must be 64 lowercase hex characters".into(),
        ));
    }

    let mut incoming_ids = BTreeSet::new();
    let mut entries: Vec<(&PackageOwner, &AdmittedWorkflow, Vec<WorkflowAsset>)> = Vec::new();
    for (owner, workflows) in packages {
        validate_package_owner(owner)?;
        if owner.scope != scope || owner.store_root != store_root {
            return Err(WorkflowCatalogError::InvalidOwner(format!(
                "package owner ({}, '{}') does not match target store ({}, '{store_root}')",
                owner.scope.as_str(),
                owner.store_root,
                scope.as_str(),
            )));
        }
        for wf in workflows {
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
            let assets = validate_and_sort_assets(&wf.assets)?;
            entries.push((owner, wf, assets));
        }
    }

    let sync_tx_id = generate_uuid_v4()?;
    run_immediate(store, |tx| {
        let conn = tx.connection();
        let mut summary = ReconcileSyncSummary::default();

        for (owner, wf, assets) in &entries {
            check_not_claimed_in_tx(tx, &wf.id)?;
            let existed = read_workflow_row_in_conn(conn, &wf.id)?;
            let staged = StagedSyncWorkflow {
                id: wf.id.clone(),
                definition_json: wf.definition_json.clone(),
                payloads_json: wf.payloads_json.clone(),
                digest: wf.digest.clone(),
                owner: (*owner).clone(),
            };
            let mutated = upsert_package_workflow_in_conn(conn, &staged, assets)?;
            match (existed.is_some(), mutated) {
                (false, _) => summary.inserted += 1,
                (true, true) => summary.updated += 1,
                (true, false) => summary.unchanged += 1,
            }
        }

        let mut stmt = conn
            .prepare(
                "SELECT id FROM workflows
                 WHERE source_kind = 'package'
                   AND source_scope = ?1
                   AND source_store_root = ?2
                 ORDER BY id ASC",
            )
            .map_err(db_err)?;
        let existing_in_store = stmt
            .query_map(params![scope.as_str(), store_root], |row| {
                row.get::<_, String>(0)
            })
            .map_err(db_err)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(db_err)?;
        drop(stmt);

        for existing_id in existing_in_store {
            if !incoming_ids.contains(&existing_id) {
                check_not_claimed_in_tx(tx, &existing_id)?;
                conn.execute(
                    "DELETE FROM workflows
                     WHERE id = ?1
                       AND source_kind = 'package'
                       AND source_scope = ?2
                       AND source_store_root = ?3",
                    params![existing_id, scope.as_str(), store_root],
                )
                .map_err(db_err)?;
                summary.pruned += 1;
            }
        }

        let prev_state = read_package_sync_state_in_conn(conn, scope, store_root)?;
        let state_already_current = prev_state
            .as_ref()
            .is_some_and(|st| st.lock_digest == lock_digest)
            && summary.inserted == 0
            && summary.updated == 0
            && summary.pruned == 0;
        if !state_already_current {
            let intent_digest = sha256_hex(
                format!(
                    "reconcile:{}:{store_root}:{lock_digest}:{sync_tx_id}",
                    scope.as_str()
                )
                .as_bytes(),
            );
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
                    scope.as_str(),
                    store_root,
                    lock_digest,
                    sync_tx_id,
                    intent_digest,
                ],
            )
            .map_err(db_err)?;
        }

        Ok(summary)
    })
}
