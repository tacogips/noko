//! Unified claim-aware, ownership-aware, and validator-gated bridge between
//! `definition_history` and the generation-15 `workflows` catalog (D39 §4.4).
#![forbid(unsafe_code)]

use noko_session::store::StoreError;
use noko_workflow::plugin::ValidationContext;
use serde_json::Value;

use crate::{
    Tx,
    definition_history::{self, VersionId},
};

use super::{
    admission::admit_workflow,
    claims::{ensure_user_writable_in_tx, register_user_workflow_in_tx},
    types::{WorkflowAsset, WorkflowCatalogError, WorkflowRecord},
};

/// Check `workflow_id_claims` and `workflows.source_kind != 'package'` when gen-15 catalog tables exist.
pub(crate) fn enforce_catalog_write_guard(
    tx: &Tx<'_>,
    workflow_id: &str,
) -> Result<(), StoreError> {
    let conn = tx.connection();
    let has_catalog: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflows')
                AND EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='workflow_id_claims')",
            [],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(|e| StoreError::Backend(e.to_string()))?;
    if !has_catalog {
        return Ok(());
    }
    ensure_user_writable_in_tx(tx, workflow_id)
        .map(|_| ())
        .map_err(|e| StoreError::InvalidHistory(e.to_string()))
}

fn with_savepoint<T>(
    tx: &Tx<'_>,
    f: impl FnOnce() -> Result<T, WorkflowCatalogError>,
) -> Result<T, WorkflowCatalogError> {
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_catalog_history_bridge")
        .map_err(|e| WorkflowCatalogError::Store(StoreError::Backend(e.to_string())))?;
    match f() {
        Ok(val) => {
            conn.execute_batch("RELEASE SAVEPOINT noko_catalog_history_bridge")
                .map_err(|e| WorkflowCatalogError::Store(StoreError::Backend(e.to_string())))?;
            Ok(val)
        }
        Err(err) => {
            let _ = conn.execute_batch(
                "ROLLBACK TO SAVEPOINT noko_catalog_history_bridge; RELEASE SAVEPOINT noko_catalog_history_bridge",
            );
            Err(err)
        }
    }
}

fn admit_for_name(
    name: &str,
    value: &Value,
    payloads_json: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<super::types::AdmittedWorkflow, WorkflowCatalogError> {
    let raw_def = serde_json::to_string(value)
        .map_err(|e| WorkflowCatalogError::InvalidJson(format!("definition value: {e}")))?;
    let admitted = admit_workflow(&raw_def, payloads_json, assets, ctx)?;
    if admitted.id != name {
        return Err(WorkflowCatalogError::InvalidWorkflowId(format!(
            "definition id '{}' does not match target workflow '{name}'",
            admitted.id
        )));
    }
    Ok(admitted)
}

/// Atomically validate via `DefaultValidator::validate_with_payloads`, update `workflows`
/// and `workflow_assets` (enforcing claims and user ownership), and commit a new history
/// version in the caller's `BEGIN IMMEDIATE` transaction.
pub fn commit_with_catalog(
    tx: &Tx<'_>,
    name: &str,
    expected: Option<VersionId>,
    value: &Value,
    payloads_json: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<(VersionId, WorkflowRecord), WorkflowCatalogError> {
    let admitted = admit_for_name(name, value, payloads_json, assets, ctx)?;
    with_savepoint(tx, || {
        let record = register_user_workflow_in_tx(tx, &admitted, true)?;
        let version = definition_history::commit_if_head(tx, name, expected, value)?;
        Ok((version, record))
    })
}

/// Atomically validate and restore a historical version into both `workflows` and `definition_heads`.
pub fn restore_with_catalog(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
    version: VersionId,
    payloads_json: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<(VersionId, WorkflowRecord), WorkflowCatalogError> {
    with_savepoint(tx, || {
        let value = definition_history::reconstruct_for(tx, name, version)?;
        let admitted = admit_for_name(name, &value, payloads_json, assets, ctx)?;
        let record = register_user_workflow_in_tx(tx, &admitted, true)?;
        let new_version = definition_history::restore_if_head(tx, name, expected, version)?;
        Ok((new_version, record))
    })
}

/// Atomically undo `definition_heads` and publish the resulting parent into `workflows`.
pub fn undo_with_catalog(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
    payloads_json: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<Option<(VersionId, WorkflowRecord)>, WorkflowCatalogError> {
    with_savepoint(tx, || {
        let Some(parent) = definition_history::undo_if_head(tx, name, expected)? else {
            return Ok(None);
        };
        let value = definition_history::reconstruct_for(tx, name, parent)?;
        let admitted = admit_for_name(name, &value, payloads_json, assets, ctx)?;
        let record = register_user_workflow_in_tx(tx, &admitted, true)?;
        Ok(Some((parent, record)))
    })
}

/// Atomically redo `definition_heads` and publish the restored child into `workflows`.
pub fn redo_with_catalog(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
    payloads_json: &str,
    assets: &[WorkflowAsset],
    ctx: &ValidationContext<'_>,
) -> Result<Option<(VersionId, WorkflowRecord)>, WorkflowCatalogError> {
    with_savepoint(tx, || {
        let Some(next_ver) = definition_history::redo_if_head(tx, name, expected)? else {
            return Ok(None);
        };
        let value = definition_history::reconstruct_for(tx, name, next_ver)?;
        let admitted = admit_for_name(name, &value, payloads_json, assets, ctx)?;
        let record = register_user_workflow_in_tx(tx, &admitted, true)?;
        Ok(Some((next_ver, record)))
    })
}
