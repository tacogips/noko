//! Connection-scoped `TEMP` workflow catalog overlay for direct temp package runs (D39 §5.4).
#![forbid(unsafe_code)]

use std::collections::BTreeSet;

use noko_sqlitex::turso::{Connection, OptionalExtension, params};

use super::{
    admission::{
        is_compact_json, is_hex64, valid_workflow_id, validate_and_sort_assets,
        validate_package_owner,
    },
    claims::{
        db_err, lookup_visible_workflow_in_conn, read_workflow_assets_in_conn,
        row_to_workflow_asset, row_to_workflow_record,
    },
    types::{
        AdmittedWorkflow, CallerVisibility, PackageOwner, WorkflowAsset, WorkflowCatalogError,
        WorkflowRecord,
    },
};

/// Connection-scoped `TEMP` DDL mirroring `main.workflows` and `main.workflow_assets`.
pub const EPHEMERAL_SCHEMA: &str = r#"
CREATE TEMP TABLE IF NOT EXISTS ephemeral_workflows (
    id                     TEXT PRIMARY KEY NOT NULL
                           CHECK (
                               length(id) > 0
                               AND length(id) <= 128
                               AND length(CAST(id AS BLOB)) = length(id)
                               AND instr(CAST(id AS BLOB), X'00') = 0
                               AND substr(id, 1, 1) GLOB '[A-Za-z0-9]'
                               AND id NOT GLOB '*[^A-Za-z0-9._-]*'
                               AND instr(id, '..') = 0
                           ),
    definition_json        TEXT NOT NULL
                           CHECK (
                               length(definition_json) >= 2
                               AND json_valid(definition_json) = 1
                               AND json_type(definition_json) = 'object'
                           ),
    payloads_json          TEXT NOT NULL DEFAULT '{}'
                           CHECK (
                               length(payloads_json) >= 2
                               AND json_valid(payloads_json) = 1
                               AND json_type(payloads_json) = 'object'
                           ),
    digest                 TEXT NOT NULL
                           CHECK (
                               length(digest) = 64
                               AND length(CAST(digest AS BLOB)) = 64
                               AND digest NOT GLOB '*[^0-9a-f]*'
                           ),
    source_kind            TEXT NOT NULL
                           CHECK (source_kind IN ('user', 'package')),
    source_scope           TEXT
                           CHECK (source_scope IS NULL OR source_scope IN ('user', 'project')),
    source_store_root      TEXT,
    source_package         TEXT,
    source_package_version TEXT,
    active                 INTEGER NOT NULL DEFAULT 1
                           CHECK (active IN (0, 1)),
    revision               INTEGER NOT NULL DEFAULT 1
                           CHECK (revision >= 1),
    created_at             TEXT NOT NULL CHECK (length(created_at) > 0),
    updated_at             TEXT NOT NULL CHECK (length(updated_at) > 0),
    CHECK (
        (source_kind = 'user'
            AND source_scope IS NULL
            AND source_store_root IS NULL
            AND source_package IS NULL
            AND source_package_version IS NULL)
        OR
        (source_kind = 'package'
            AND source_scope IS NOT NULL AND source_scope IN ('user', 'project')
            AND source_store_root IS NOT NULL AND length(source_store_root) > 0 AND substr(source_store_root, 1, 1) = '/' AND instr(CAST(source_store_root AS BLOB), X'00') = 0
            AND source_package IS NOT NULL AND length(source_package) > 0 AND instr(CAST(source_package AS BLOB), X'00') = 0)
    )
);

CREATE TEMP TABLE IF NOT EXISTS ephemeral_workflow_assets (
    workflow_id   TEXT NOT NULL REFERENCES ephemeral_workflows(id) ON DELETE CASCADE,
    revision      INTEGER NOT NULL CHECK (revision >= 1),
    relative_path TEXT NOT NULL
                  CHECK (
                      length(relative_path) > 0
                      AND substr(relative_path, 1, 1) <> '/'
                      AND substr(relative_path, length(relative_path), 1) <> '/'
                      AND instr(relative_path, '//') = 0
                      AND instr(relative_path, char(92)) = 0
                      AND instr(CAST(relative_path AS BLOB), X'00') = 0
                      AND relative_path <> '.'
                      AND relative_path <> '..'
                      AND instr('/' || relative_path || '/', '/./') = 0
                      AND instr('/' || relative_path || '/', '/../') = 0
                  ),
    asset_kind    TEXT NOT NULL CHECK (asset_kind IN ('file', 'dir')),
    is_executable INTEGER NOT NULL DEFAULT 0 CHECK (is_executable IN (0, 1)),
    sha256        TEXT,
    content       BLOB,
    PRIMARY KEY (workflow_id, revision, relative_path),
    CHECK (
        (asset_kind = 'file'
            AND sha256 IS NOT NULL AND length(sha256) = 64 AND length(CAST(sha256 AS BLOB)) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'
            AND content IS NOT NULL)
        OR
        (asset_kind = 'dir'
            AND is_executable = 0
            AND sha256 IS NULL
            AND content IS NULL)
    )
);
"#;

/// Ensure `temp.ephemeral_workflows` and `temp.ephemeral_workflow_assets` exist on `conn`.
pub fn ensure_ephemeral_tables(conn: &Connection) -> Result<(), WorkflowCatalogError> {
    conn.execute_batch(EPHEMERAL_SCHEMA).map_err(db_err)
}

/// Clear all connection-scoped ephemeral workflow rows and assets.
pub fn clear_ephemeral_workflows(conn: &Connection) -> Result<(), WorkflowCatalogError> {
    if !ephemeral_table_exists(conn)? {
        return Ok(());
    }
    conn.execute("DELETE FROM temp.ephemeral_workflow_assets", [])
        .map_err(db_err)?;
    conn.execute("DELETE FROM temp.ephemeral_workflows", [])
        .map_err(db_err)?;
    Ok(())
}

/// Populate `temp.ephemeral_workflows` and `temp.ephemeral_workflow_assets` on `conn`
/// without mutating `main.workflows` or `main.workflow_assets`.
pub fn populate_ephemeral_workflows(
    conn: &Connection,
    owner: &PackageOwner,
    workflows: &[AdmittedWorkflow],
) -> Result<Vec<WorkflowRecord>, WorkflowCatalogError> {
    validate_package_owner(owner)?;
    let mut seen = BTreeSet::new();
    let mut validated_assets = Vec::with_capacity(workflows.len());
    for wf in workflows {
        if !valid_workflow_id(&wf.id) {
            return Err(WorkflowCatalogError::InvalidWorkflowId(wf.id.clone()));
        }
        if !seen.insert(wf.id.as_str()) {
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
        validated_assets.push(validate_and_sort_assets(&wf.assets)?);
    }

    ensure_ephemeral_tables(conn)?;
    conn.execute_batch("SAVEPOINT noko_ephemeral_populate")
        .map_err(db_err)?;
    let result = (|| -> Result<Vec<WorkflowRecord>, WorkflowCatalogError> {
        conn.execute("DELETE FROM temp.ephemeral_workflow_assets", [])
            .map_err(db_err)?;
        conn.execute("DELETE FROM temp.ephemeral_workflows", [])
            .map_err(db_err)?;
        let mut records = Vec::with_capacity(workflows.len());
        for (wf, assets) in workflows.iter().zip(validated_assets.iter()) {
            conn.execute(
                "INSERT INTO temp.ephemeral_workflows(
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
                    owner.scope.as_str(),
                    owner.store_root,
                    owner.package_name,
                    owner.package_version,
                ],
            )
            .map_err(db_err)?;
            for asset in assets {
                conn.execute(
                    "INSERT INTO temp.ephemeral_workflow_assets(
                        workflow_id, revision, relative_path, asset_kind, is_executable, sha256, content
                     ) VALUES(?1, 1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        wf.id,
                        asset.relative_path,
                        asset.kind.as_str(),
                        i64::from(asset.is_executable),
                        asset.sha256,
                        asset.content,
                    ],
                )
                .map_err(db_err)?;
            }
            let rec = conn
                .query_row(
                    "SELECT id, definition_json, payloads_json, digest, source_kind, source_scope,
                            source_store_root, source_package, source_package_version, active,
                            revision, created_at, updated_at
                     FROM temp.ephemeral_workflows WHERE id = ?1",
                    params![&wf.id],
                    row_to_workflow_record,
                )
                .map_err(db_err)?;
            records.push(rec);
        }
        Ok(records)
    })();
    match result {
        Ok(records) => {
            conn.execute_batch("RELEASE SAVEPOINT noko_ephemeral_populate")
                .map_err(db_err)?;
            Ok(records)
        }
        Err(err) => {
            let _ = conn.execute_batch(
                "ROLLBACK TO SAVEPOINT noko_ephemeral_populate; RELEASE SAVEPOINT noko_ephemeral_populate",
            );
            Err(err)
        }
    }
}

fn ephemeral_table_exists(conn: &Connection) -> Result<bool, WorkflowCatalogError> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_temp_master WHERE type = 'table' AND name = 'ephemeral_workflows')",
        [],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    )
    .map_err(db_err)
}

/// Overlay lookup: checks `temp.ephemeral_workflows` first, then caller-visible `main.workflows`.
///
/// Returns `(record, from_ephemeral)`.
pub fn lookup_with_ephemeral_overlay(
    conn: &Connection,
    id: &str,
    visibility: &CallerVisibility,
) -> Result<Option<(WorkflowRecord, bool)>, WorkflowCatalogError> {
    if ephemeral_table_exists(conn)?
        && let Some(row) = conn
            .query_row(
                "SELECT id, definition_json, payloads_json, digest, source_kind, source_scope,
                        source_store_root, source_package, source_package_version, active,
                        revision, created_at, updated_at
                 FROM temp.ephemeral_workflows WHERE id = ?1",
                params![id],
                row_to_workflow_record,
            )
            .optional()
            .map_err(db_err)?
    {
        return Ok(Some((row, true)));
    }
    Ok(lookup_visible_workflow_in_conn(conn, id, visibility)?.map(|row| (row, false)))
}

/// Read assets from `temp.ephemeral_workflow_assets` when `from_ephemeral` is true,
/// otherwise from `main.workflow_assets`.
pub fn read_assets_with_ephemeral_overlay(
    conn: &Connection,
    workflow_id: &str,
    revision: i64,
    from_ephemeral: bool,
) -> Result<Vec<WorkflowAsset>, WorkflowCatalogError> {
    if from_ephemeral {
        if !ephemeral_table_exists(conn)? {
            return Ok(Vec::new());
        }
        let mut stmt = conn
            .prepare(
                "SELECT relative_path, asset_kind, is_executable, sha256, content
                 FROM temp.ephemeral_workflow_assets
                 WHERE workflow_id = ?1 AND revision = ?2
                 ORDER BY relative_path ASC",
            )
            .map_err(db_err)?;
        stmt.query_map(params![workflow_id, revision], row_to_workflow_asset)
            .map_err(db_err)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(db_err)
    } else {
        read_workflow_assets_in_conn(conn, workflow_id, revision)
    }
}
