//! Single SQLite catalog write seam and caller-visibility read seam.
#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use noko_session::store::StoreError;
use rusqlite::{Connection, OptionalExtension, Row, params};

use crate::{SqliteStore, Tx};

use super::{
    admission::{is_compact_json, is_hex64, valid_workflow_id, validate_and_sort_assets},
    types::{
        AdmittedWorkflow, AssetKind, CallerVisibility, PackageScope, WorkflowAsset,
        WorkflowCatalogError, WorkflowClaim, WorkflowListFilter, WorkflowRecord,
        WorkflowSourceKind,
    },
};

pub(crate) fn run_immediate<T>(
    store: &SqliteStore,
    f: impl FnOnce(&Tx<'_>) -> Result<T, WorkflowCatalogError>,
) -> Result<T, WorkflowCatalogError> {
    let mut err_slot: Option<WorkflowCatalogError> = None;
    let res = store.immediate_transaction(|tx| match f(tx) {
        Ok(val) => Ok(val),
        Err(err) => {
            err_slot = Some(err);
            Err(StoreError::Backend(
                "workflow catalog transaction aborted".into(),
            ))
        }
    });
    match res {
        Ok(val) => Ok(val),
        Err(store_err) => Err(err_slot.unwrap_or(WorkflowCatalogError::Store(store_err))),
    }
}

pub(crate) fn run_read<T>(
    store: &SqliteStore,
    f: impl FnOnce(&Tx<'_>) -> Result<T, WorkflowCatalogError>,
) -> Result<T, WorkflowCatalogError> {
    let mut err_slot: Option<WorkflowCatalogError> = None;
    let res = store.transaction(|tx| match f(tx) {
        Ok(val) => Ok(val),
        Err(err) => {
            err_slot = Some(err);
            Err(StoreError::Backend(
                "workflow catalog read transaction aborted".into(),
            ))
        }
    });
    match res {
        Ok(val) => Ok(val),
        Err(store_err) => Err(err_slot.unwrap_or(WorkflowCatalogError::Store(store_err))),
    }
}

pub(crate) fn db_err(error: impl std::fmt::Display) -> WorkflowCatalogError {
    WorkflowCatalogError::Store(StoreError::Backend(error.to_string()))
}

pub(crate) fn row_to_workflow_record(row: &Row<'_>) -> rusqlite::Result<WorkflowRecord> {
    let source_kind_raw: String = row.get(4)?;
    let source_scope_raw: Option<String> = row.get(5)?;
    let active_raw: i64 = row.get(9)?;
    let source_kind = WorkflowSourceKind::parse(&source_kind_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            4,
            rusqlite::types::Type::Text,
            format!("invalid source_kind '{source_kind_raw}'").into(),
        )
    })?;
    let source_scope = match source_scope_raw {
        Some(raw) => Some(PackageScope::parse(&raw).ok_or_else(|| {
            rusqlite::Error::FromSqlConversionFailure(
                5,
                rusqlite::types::Type::Text,
                format!("invalid source_scope '{raw}'").into(),
            )
        })?),
        None => None,
    };
    Ok(WorkflowRecord {
        id: row.get(0)?,
        definition_json: row.get(1)?,
        payloads_json: row.get(2)?,
        digest: row.get(3)?,
        source_kind,
        source_scope,
        source_store_root: row.get(6)?,
        source_package: row.get(7)?,
        source_package_version: row.get(8)?,
        active: active_raw != 0,
        revision: row.get(10)?,
        created_at: row.get(11)?,
        updated_at: row.get(12)?,
    })
}

pub(crate) fn row_to_workflow_asset(row: &Row<'_>) -> rusqlite::Result<WorkflowAsset> {
    let kind_raw: String = row.get(1)?;
    let is_exec_raw: i64 = row.get(2)?;
    let kind = AssetKind::parse(&kind_raw).ok_or_else(|| {
        rusqlite::Error::FromSqlConversionFailure(
            1,
            rusqlite::types::Type::Text,
            format!("invalid asset_kind '{kind_raw}'").into(),
        )
    })?;
    Ok(WorkflowAsset {
        relative_path: row.get(0)?,
        kind,
        is_executable: is_exec_raw != 0,
        sha256: row.get(3)?,
        content: row.get(4)?,
    })
}

pub(crate) fn read_workflow_row_in_conn(
    conn: &Connection,
    id: &str,
) -> Result<Option<WorkflowRecord>, WorkflowCatalogError> {
    conn.query_row(
        "SELECT id, definition_json, payloads_json, digest, source_kind, source_scope,
                source_store_root, source_package, source_package_version, active,
                revision, created_at, updated_at
         FROM workflows WHERE id = ?1",
        [id],
        row_to_workflow_record,
    )
    .optional()
    .map_err(db_err)
}

pub(crate) fn read_claim_in_conn(
    conn: &Connection,
    workflow_id: &str,
) -> Result<Option<WorkflowClaim>, WorkflowCatalogError> {
    conn.query_row(
        "SELECT workflow_id, claim_tx_id, source_scope, store_root, package_name, created_at
         FROM workflow_id_claims WHERE workflow_id = ?1",
        [workflow_id],
        |row| {
            let scope_raw: String = row.get(2)?;
            let source_scope = PackageScope::parse(&scope_raw).ok_or_else(|| {
                rusqlite::Error::FromSqlConversionFailure(
                    2,
                    rusqlite::types::Type::Text,
                    format!("invalid source_scope '{scope_raw}'").into(),
                )
            })?;
            Ok(WorkflowClaim {
                workflow_id: row.get(0)?,
                claim_tx_id: row.get(1)?,
                source_scope,
                store_root: row.get(3)?,
                package_name: row.get(4)?,
                created_at: row.get(5)?,
            })
        },
    )
    .optional()
    .map_err(db_err)
}

/// Fail closed if `workflow_id` is currently claimed in `workflow_id_claims`.
pub fn check_not_claimed_in_tx(tx: &Tx<'_>, workflow_id: &str) -> Result<(), WorkflowCatalogError> {
    if let Some(claim) = read_claim_in_conn(tx.connection(), workflow_id)? {
        return Err(WorkflowCatalogError::WorkflowIdClaimed {
            claim: Box::new(claim),
        });
    }
    Ok(())
}

/// Verify `workflow_id` is neither claimed nor package-owned inside an active transaction.
pub fn ensure_user_writable_in_tx(
    tx: &Tx<'_>,
    workflow_id: &str,
) -> Result<Option<WorkflowRecord>, WorkflowCatalogError> {
    check_not_claimed_in_tx(tx, workflow_id)?;
    let existing = read_workflow_row_in_conn(tx.connection(), workflow_id)?;
    if let Some(ref row) = existing
        && row.source_kind == WorkflowSourceKind::Package
    {
        return Err(WorkflowCatalogError::OwnershipConflict {
            id: workflow_id.to_owned(),
            reason: "workflow is package-owned; manage it via 'noko package' commands".into(),
        });
    }
    Ok(existing)
}

fn check_not_pinned_by_active_session(
    tx: &Tx<'_>,
    workflow_id: &str,
) -> Result<(), WorkflowCatalogError> {
    let conn = tx.connection();
    let has_session_tables: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflow_execution_owners')
                AND EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflow_session_claims')",
            [],
            |row| row.get(0),
        )
        .map_err(db_err)?;
    if !has_session_tables {
        return Ok(());
    }
    let pinned: bool = conn
        .query_row(
            "SELECT EXISTS(
                SELECT 1
                FROM workflow_execution_owners o
                JOIN workflow_session_claims c ON c.session_id = o.session_id
                WHERE o.workflow_name = ?1 AND c.phase <> 'released'
            )",
            [workflow_id],
            |row| row.get(0),
        )
        .map_err(db_err)?;
    if pinned {
        return Err(WorkflowCatalogError::PinnedByActiveSession {
            id: workflow_id.to_owned(),
        });
    }
    Ok(())
}

fn verify_admitted_invariants(
    admitted: &AdmittedWorkflow,
) -> Result<Vec<WorkflowAsset>, WorkflowCatalogError> {
    if !valid_workflow_id(&admitted.id) {
        return Err(WorkflowCatalogError::InvalidWorkflowId(admitted.id.clone()));
    }
    if !is_compact_json(&admitted.definition_json) {
        return Err(WorkflowCatalogError::NotCompactJson(
            "definition_json must be compact JSON".into(),
        ));
    }
    if !is_compact_json(&admitted.payloads_json) {
        return Err(WorkflowCatalogError::NotCompactJson(
            "payloads_json must be compact JSON".into(),
        ));
    }
    if !is_hex64(&admitted.digest) {
        return Err(WorkflowCatalogError::InvalidJson(
            "workflow digest must be 64 lowercase hex characters".into(),
        ));
    }
    validate_and_sort_assets(&admitted.assets)
}

pub(crate) fn write_workflow_assets_in_conn(
    conn: &Connection,
    workflow_id: &str,
    revision: i64,
    assets: &[WorkflowAsset],
) -> Result<(), WorkflowCatalogError> {
    conn.execute(
        "DELETE FROM workflow_assets WHERE workflow_id = ?1 AND revision = ?2",
        params![workflow_id, revision],
    )
    .map_err(db_err)?;
    for asset in assets {
        conn.execute(
            "INSERT INTO workflow_assets(workflow_id, revision, relative_path, asset_kind, is_executable, sha256, content)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                workflow_id,
                revision,
                asset.relative_path,
                asset.kind.as_str(),
                i64::from(asset.is_executable),
                asset.sha256,
                asset.content,
            ],
        )
        .map_err(db_err)?;
    }
    Ok(())
}

/// Register a user-owned workflow inside a caller-owned `BEGIN IMMEDIATE` transaction.
pub fn register_user_workflow_in_tx(
    tx: &Tx<'_>,
    admitted: &AdmittedWorkflow,
    overwrite: bool,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    let assets = verify_admitted_invariants(admitted)?;
    let existing = ensure_user_writable_in_tx(tx, &admitted.id)?;
    let conn = tx.connection();
    let new_revision = match existing {
        None => {
            conn.execute(
                "INSERT INTO workflows(
                    id, definition_json, payloads_json, digest,
                    source_kind, source_scope, source_store_root, source_package, source_package_version,
                    active, revision, created_at, updated_at
                 ) VALUES(
                    ?1, ?2, ?3, ?4,
                    'user', NULL, NULL, NULL, NULL,
                    1, 1,
                    strftime('%Y-%m-%dT%H:%M:%fZ','now'),
                    strftime('%Y-%m-%dT%H:%M:%fZ','now')
                 )",
                params![
                    admitted.id,
                    admitted.definition_json,
                    admitted.payloads_json,
                    admitted.digest,
                ],
            )
            .map_err(db_err)?;
            1
        }
        Some(row) => {
            if !overwrite {
                return Err(WorkflowCatalogError::WorkflowAlreadyExists {
                    id: admitted.id.clone(),
                });
            }
            let next_rev = row
                .revision
                .checked_add(1)
                .ok_or_else(|| db_err("workflow revision overflow"))?;
            conn.execute(
                "UPDATE workflows
                 SET definition_json = ?2, payloads_json = ?3, digest = ?4,
                     revision = ?5, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
                 WHERE id = ?1 AND source_kind = 'user'",
                params![
                    admitted.id,
                    admitted.definition_json,
                    admitted.payloads_json,
                    admitted.digest,
                    next_rev,
                ],
            )
            .map_err(db_err)?;
            next_rev
        }
    };
    write_workflow_assets_in_conn(conn, &admitted.id, new_revision, &assets)?;
    read_workflow_row_in_conn(conn, &admitted.id)?
        .ok_or_else(|| db_err("registered workflow row disappeared"))
}

/// Register a user-owned workflow atomically in `BEGIN IMMEDIATE`.
pub fn register_user_workflow(
    store: &SqliteStore,
    admitted: &AdmittedWorkflow,
    overwrite: bool,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    run_immediate(store, |tx| {
        register_user_workflow_in_tx(tx, admitted, overwrite)
    })
}

/// Atomically import a batch of user-owned workflows in a single `BEGIN IMMEDIATE` transaction.
pub fn import_user_workflows_atomic(
    store: &SqliteStore,
    batch: &[AdmittedWorkflow],
    overwrite: bool,
) -> Result<Vec<WorkflowRecord>, WorkflowCatalogError> {
    let mut seen = BTreeSet::new();
    for item in batch {
        if !seen.insert(item.id.as_str()) {
            return Err(WorkflowCatalogError::WorkflowAlreadyExists {
                id: item.id.clone(),
            });
        }
    }
    run_immediate(store, |tx| {
        let mut records = Vec::with_capacity(batch.len());
        for item in batch {
            records.push(register_user_workflow_in_tx(tx, item, overwrite)?);
        }
        Ok(records)
    })
}

/// Update an existing user-owned workflow inside a caller-owned `BEGIN IMMEDIATE` transaction.
pub fn update_user_workflow_in_tx(
    tx: &Tx<'_>,
    admitted: &AdmittedWorkflow,
    expected_revision: Option<i64>,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    let assets = verify_admitted_invariants(admitted)?;
    let existing = ensure_user_writable_in_tx(tx, &admitted.id)?.ok_or_else(|| {
        WorkflowCatalogError::NotFound {
            id: admitted.id.clone(),
        }
    })?;
    if let Some(expected) = expected_revision
        && existing.revision != expected
    {
        return Err(WorkflowCatalogError::RevisionMismatch {
            id: admitted.id.clone(),
            expected,
            actual: existing.revision,
        });
    }
    let next_rev = existing
        .revision
        .checked_add(1)
        .ok_or_else(|| db_err("workflow revision overflow"))?;
    let conn = tx.connection();
    conn.execute(
        "UPDATE workflows
         SET definition_json = ?2, payloads_json = ?3, digest = ?4,
             revision = ?5, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ','now')
         WHERE id = ?1 AND source_kind = 'user'",
        params![
            admitted.id,
            admitted.definition_json,
            admitted.payloads_json,
            admitted.digest,
            next_rev,
        ],
    )
    .map_err(db_err)?;
    write_workflow_assets_in_conn(conn, &admitted.id, next_rev, &assets)?;
    read_workflow_row_in_conn(conn, &admitted.id)?
        .ok_or_else(|| db_err("updated workflow row disappeared"))
}

/// Update an existing user-owned workflow atomically in `BEGIN IMMEDIATE`.
pub fn update_user_workflow(
    store: &SqliteStore,
    admitted: &AdmittedWorkflow,
    expected_revision: Option<i64>,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    run_immediate(store, |tx| {
        update_user_workflow_in_tx(tx, admitted, expected_revision)
    })
}

/// Delete a user-owned workflow inside a caller-owned `BEGIN IMMEDIATE` transaction.
pub fn delete_user_workflow_in_tx(tx: &Tx<'_>, id: &str) -> Result<(), WorkflowCatalogError> {
    let existing = ensure_user_writable_in_tx(tx, id)?;
    if existing.is_none() {
        return Err(WorkflowCatalogError::NotFound { id: id.to_owned() });
    }
    check_not_pinned_by_active_session(tx, id)?;
    tx.connection()
        .execute(
            "DELETE FROM workflows WHERE id = ?1 AND source_kind = 'user'",
            [id],
        )
        .map_err(db_err)?;
    Ok(())
}

/// Delete a user-owned workflow atomically in `BEGIN IMMEDIATE`.
pub fn delete_user_workflow(store: &SqliteStore, id: &str) -> Result<(), WorkflowCatalogError> {
    run_immediate(store, |tx| delete_user_workflow_in_tx(tx, id))
}

/// Toggle `active` (`1`/`0`) on a caller-visible workflow inside a caller-owned transaction.
pub fn set_workflow_active_in_tx(
    tx: &Tx<'_>,
    id: &str,
    active: bool,
    visibility: &CallerVisibility,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    check_not_claimed_in_tx(tx, id)?;
    let conn = tx.connection();
    let Some(row) = read_workflow_row_in_conn(conn, id)? else {
        return Err(WorkflowCatalogError::NotFound { id: id.to_owned() });
    };
    if !row.is_visible_to(visibility) {
        return Err(WorkflowCatalogError::NotFound { id: id.to_owned() });
    }
    conn.execute(
        "UPDATE workflows SET active = ?2, updated_at = strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id = ?1",
        params![id, i64::from(active)],
    )
    .map_err(db_err)?;
    read_workflow_row_in_conn(conn, id)?.ok_or_else(|| db_err("workflow row disappeared"))
}

/// Toggle `active` (`1`/`0`) on a caller-visible workflow atomically in `BEGIN IMMEDIATE`.
pub fn set_workflow_active(
    store: &SqliteStore,
    id: &str,
    active: bool,
    visibility: &CallerVisibility,
) -> Result<WorkflowRecord, WorkflowCatalogError> {
    run_immediate(store, |tx| {
        set_workflow_active_in_tx(tx, id, active, visibility)
    })
}

/// Lookup one workflow by ID, enforcing caller visibility on a borrowed connection.
pub fn lookup_visible_workflow_in_conn(
    conn: &Connection,
    id: &str,
    visibility: &CallerVisibility,
) -> Result<Option<WorkflowRecord>, WorkflowCatalogError> {
    let row = read_workflow_row_in_conn(conn, id)?;
    Ok(row.filter(|record| record.is_visible_to(visibility)))
}

/// Lookup one workflow by ID, enforcing caller visibility.
pub fn lookup_visible_workflow(
    store: &SqliteStore,
    id: &str,
    visibility: &CallerVisibility,
) -> Result<Option<WorkflowRecord>, WorkflowCatalogError> {
    run_read(store, |tx| {
        lookup_visible_workflow_in_conn(tx.connection(), id, visibility)
    })
}

/// List caller-visible workflows matching `filter` on a borrowed connection.
pub fn list_visible_workflows_in_conn(
    conn: &Connection,
    filter: &WorkflowListFilter,
) -> Result<Vec<WorkflowRecord>, WorkflowCatalogError> {
    let mut stmt = conn
        .prepare(
            "SELECT id, definition_json, payloads_json, digest, source_kind, source_scope,
                    source_store_root, source_package, source_package_version, active,
                    revision, created_at, updated_at
             FROM workflows
             ORDER BY id ASC",
        )
        .map_err(db_err)?;
    let rows = stmt
        .query_map([], row_to_workflow_record)
        .map_err(db_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db_err)?;
    let query_lower = filter.query.as_deref().map(str::to_ascii_lowercase);
    Ok(rows
        .into_iter()
        .filter(|row| row.is_visible_to(&filter.visibility))
        .filter(|row| {
            filter
                .source_kind
                .is_none_or(|kind| row.source_kind == kind)
        })
        .filter(|row| {
            filter
                .package_name
                .as_deref()
                .is_none_or(|pkg| row.source_package.as_deref() == Some(pkg))
        })
        .filter(|row| filter.active.is_none_or(|active| row.active == active))
        .filter(|row| {
            query_lower
                .as_deref()
                .is_none_or(|q| row.id.to_ascii_lowercase().contains(q))
        })
        .collect())
}

/// List caller-visible workflows matching `filter`.
pub fn list_visible_workflows(
    store: &SqliteStore,
    filter: &WorkflowListFilter,
) -> Result<Vec<WorkflowRecord>, WorkflowCatalogError> {
    run_read(store, |tx| {
        list_visible_workflows_in_conn(tx.connection(), filter)
    })
}

/// Read persisted assets for `(workflow_id, revision)` sorted by `relative_path`.
pub fn read_workflow_assets_in_conn(
    conn: &Connection,
    workflow_id: &str,
    revision: i64,
) -> Result<Vec<WorkflowAsset>, WorkflowCatalogError> {
    let mut stmt = conn
        .prepare(
            "SELECT relative_path, asset_kind, is_executable, sha256, content
             FROM workflow_assets
             WHERE workflow_id = ?1 AND revision = ?2
             ORDER BY relative_path ASC",
        )
        .map_err(db_err)?;
    stmt.query_map(params![workflow_id, revision], row_to_workflow_asset)
        .map_err(db_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db_err)
}

/// Read persisted assets for `(workflow_id, revision)` sorted by `relative_path`.
pub fn read_workflow_assets(
    store: &SqliteStore,
    workflow_id: &str,
    revision: i64,
) -> Result<Vec<WorkflowAsset>, WorkflowCatalogError> {
    run_read(store, |tx| {
        read_workflow_assets_in_conn(tx.connection(), workflow_id, revision)
    })
}

/// Read the immutable `catalog_authority.authority_id` from a borrowed connection.
pub fn read_catalog_authority_in_conn(conn: &Connection) -> Result<String, WorkflowCatalogError> {
    conn.query_row(
        "SELECT authority_id FROM catalog_authority WHERE id = 1",
        [],
        |row| row.get::<_, String>(0),
    )
    .map_err(db_err)
}

/// Read the immutable `catalog_authority.authority_id` from `SqliteStore`.
pub fn read_catalog_authority(store: &SqliteStore) -> Result<String, WorkflowCatalogError> {
    run_read(store, |tx| read_catalog_authority_in_conn(tx.connection()))
}
