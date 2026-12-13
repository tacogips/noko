//! SQLite-local, caller-transaction-scoped definition history.
use std::collections::{BTreeSet, HashMap, HashSet};

use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::store::StoreError;
use noko_sqlitex::turso::{OptionalExtension, params};
use serde_json::Value;

use crate::error::backend as db;
use crate::tx::Tx;

pub(crate) const SCHEMA: &str = r"
CREATE TABLE IF NOT EXISTS definition_versions (
 id INTEGER PRIMARY KEY AUTOINCREMENT, parent_id INTEGER, parent_digest TEXT, document TEXT NOT NULL, digest TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS definition_heads (name TEXT PRIMARY KEY, version_id INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS definition_version_owners (version_id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS definition_revisions (name TEXT PRIMARY KEY, revision INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS definition_redo (name TEXT NOT NULL, position INTEGER NOT NULL, version_id INTEGER NOT NULL, PRIMARY KEY(name, position));
CREATE TABLE IF NOT EXISTS definition_pins (session_id TEXT NOT NULL, version_id INTEGER NOT NULL, PRIMARY KEY(session_id, version_id));
";

/// Lifecycle metadata, created on demand for databases admitted before this feature.
fn ensure_lifecycle(tx: &Tx<'_>) -> Result<(), StoreError> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS definition_source_baselines (name TEXT PRIMARY KEY, version_id INTEGER NOT NULL, digest TEXT NOT NULL);
         CREATE TABLE IF NOT EXISTS definition_audit (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, version_id INTEGER NOT NULL, actor TEXT NOT NULL, reason TEXT NOT NULL, operation TEXT NOT NULL);",
    ).map_err(db)?;
    let has_created_at = {
        let mut statement = tx
            .connection()
            .prepare("PRAGMA table_info(definition_audit)")
            .map_err(db)?;
        let columns = statement
            .query_map([], |row| row.get::<_, String>(1))
            .map_err(db)?;
        let columns = columns.collect::<Result<Vec<_>, _>>().map_err(db)?;
        columns.iter().any(|name| name == "created_at")
    };
    if !has_created_at {
        tx.connection()
            .execute(
                "ALTER TABLE definition_audit ADD COLUMN created_at TEXT",
                [],
            )
            .map_err(db)?;
    }
    Ok(())
}

/// Return the last imported source version and digest, verifying workflow ownership.
pub fn source_baseline(tx: &Tx<'_>, name: &str) -> Result<Option<(VersionId, String)>, StoreError> {
    ensure_lifecycle(tx)?;
    let baseline = tx
        .connection()
        .query_row(
            "SELECT version_id, digest FROM definition_source_baselines WHERE name=?1",
            params![name],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?)),
        )
        .optional()
        .map_err(db)?;
    if let Some((id, _)) = &baseline {
        reconstruct_for(tx, name, *id)?;
    }
    Ok(baseline)
}

/// Persisted audit fields; older databases do not contain richer metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuditRecord {
    pub id: i64,
    pub version_id: VersionId,
    pub actor: String,
    pub reason: String,
    pub operation: String,
    pub created_at: Option<String>,
    pub retained: bool,
}

/// Return bounded, newest-first audit events for exactly one workflow.
pub fn audit_records(
    tx: &Tx<'_>,
    name: &str,
    limit: usize,
) -> Result<Vec<AuditRecord>, StoreError> {
    if limit > 1000 {
        return Err(invalid("audit limit exceeds maximum"));
    }
    ensure_lifecycle(tx)?;
    let mut statement = tx.connection().prepare_cached(
        "SELECT a.id, a.version_id, a.actor, a.reason, a.operation, a.created_at, EXISTS(SELECT 1 FROM definition_version_owners o WHERE o.version_id=a.version_id AND o.name=a.name) FROM definition_audit a WHERE a.name=?1 ORDER BY a.id DESC LIMIT ?2"
    ).map_err(db)?;
    let rows = statement
        .query_map(params![name, limit as i64], |row| {
            Ok(AuditRecord {
                id: row.get(0)?,
                version_id: row.get(1)?,
                actor: row.get(2)?,
                reason: row.get(3)?,
                operation: row.get(4)?,
                created_at: row.get(5)?,
                retained: row.get::<_, i64>(6).map(|v| v != 0)?,
            })
        })
        .map_err(db)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(db)
}

/// Atomically update the source baseline and append an audit record. The caller
/// must use an immediate transaction and fence both head and revision first.
pub fn record_source(
    tx: &Tx<'_>,
    name: &str,
    version: VersionId,
    digest: &str,
    actor: &str,
    reason: &str,
    operation: &str,
) -> Result<(), StoreError> {
    atomic(tx, || {
        if digest.is_empty()
            || actor.trim().is_empty()
            || reason.trim().is_empty()
            || operation.is_empty()
        {
            return Err(invalid("invalid source audit"));
        }
        require_head(tx, name, Some(version))?;
        reconstruct_for(tx, name, version)?;
        ensure_lifecycle(tx)?;
        tx.connection().execute(
            "INSERT INTO definition_source_baselines(name,version_id,digest) VALUES(?1,?2,?3) ON CONFLICT(name) DO UPDATE SET version_id=excluded.version_id,digest=excluded.digest",
            params![name, version, digest],
        ).map_err(db)?;
        tx.connection().execute(
            "INSERT INTO definition_audit(name,version_id,actor,reason,operation,created_at) VALUES(?1,?2,?3,?4,?5,strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
            params![name, version, actor, reason, operation],
        ).map_err(db)?;
        bump_revision(tx, name)
    })
}

/// Append an audit event for a verified current version within the caller's transaction.
pub fn record_audit(
    tx: &Tx<'_>,
    name: &str,
    version: VersionId,
    actor: &str,
    reason: &str,
    operation: &str,
) -> Result<(), StoreError> {
    if actor.trim().is_empty() || reason.trim().is_empty() || operation.is_empty() {
        return Err(invalid("invalid audit"));
    }
    require_head(tx, name, Some(version))?;
    reconstruct_for(tx, name, version)?;
    ensure_lifecycle(tx)?;
    tx.connection().execute(
        "INSERT INTO definition_audit(name,version_id,actor,reason,operation,created_at) VALUES(?1,?2,?3,?4,?5,strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
        params![name, version, actor, reason, operation],
    ).map_err(db)?;
    Ok(())
}

/// Remove precisely the requested workflow-owned versions, preserving all other workflows.
/// The caller must hold an immediate transaction and fence the head and revision.
pub fn remove_owned_versions(
    tx: &Tx<'_>,
    name: &str,
    remove: &BTreeSet<VersionId>,
) -> Result<(), StoreError> {
    atomic(tx, || {
        verified_redo(tx, name)?;
        for id in remove {
            reconstruct_for(tx, name, *id)?;
            tx.connection()
                .execute(
                    "DELETE FROM definition_redo WHERE name=?1 AND version_id=?2",
                    params![name, id],
                )
                .map_err(db)?;
        }
        let mut stmt = tx
            .connection()
            .prepare_cached("SELECT id FROM definition_versions")
            .map_err(db)?;
        let all = stmt
            .query_map([], |row| row.get::<_, i64>(0))
            .map_err(db)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(db)?;
        drop(stmt);
        let keep: Vec<_> = all.into_iter().filter(|id| !remove.contains(id)).collect();
        let deleted = retain_versions_inner(tx, &keep)?;
        if deleted != remove.len() {
            return Err(invalid("protected version cannot be removed"));
        }
        verified_redo(tx, name)?;
        Ok(())
    })
}

/// Return chronological active ancestry followed by the verified redo chain.
pub fn history_with_redo(tx: &Tx<'_>, name: &str) -> Result<(Vec<VersionId>, usize), StoreError> {
    let mut versions = history(tx, name, usize::MAX)?;
    versions.reverse();
    let cursor = versions
        .len()
        .checked_sub(1)
        .ok_or_else(|| invalid("missing definition head"))?;
    versions.extend(verified_redo(tx, name)?);
    Ok((versions, cursor))
}

/// Return pinned version IDs belonging to this workflow.
pub fn pinned_for(tx: &Tx<'_>, name: &str) -> Result<BTreeSet<VersionId>, StoreError> {
    let mut stmt = tx
        .connection()
        .prepare_cached("SELECT DISTINCT version_id FROM definition_pins")
        .map_err(db)?;
    let ids = stmt
        .query_map([], |row| row.get::<_, i64>(0))
        .map_err(db)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db)?;
    ensure_owners(tx)?;
    let (chain, _) = history_with_redo(tx, name)?;
    let mut result = BTreeSet::new();
    for id in ids {
        reconstruct(tx, id)?;
        let owner: Option<String> = tx
            .connection()
            .query_row(
                "SELECT name FROM definition_version_owners WHERE version_id=?1",
                params![id],
                |row| row.get(0),
            )
            .optional()
            .map_err(db)?;
        if owner.as_deref() == Some(name) || (owner.is_none() && chain.contains(&id)) {
            reconstruct_for(tx, name, id)?;
            result.insert(id);
        }
    }
    Ok(result)
}

/// Persistent version identifier, stable even after retention.
pub type VersionId = i64;

fn invalid(message: &str) -> StoreError {
    StoreError::InvalidHistory(message.to_owned())
}
fn atomic<T>(
    tx: &Tx<'_>,
    operation: impl FnOnce() -> Result<T, StoreError>,
) -> Result<T, StoreError> {
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_definition_history")
        .map_err(db)?;
    match operation() {
        Ok(value) => {
            conn.execute_batch("RELEASE SAVEPOINT noko_definition_history")
                .map_err(db)?;
            Ok(value)
        }
        Err(error) => {
            conn.execute_batch("ROLLBACK TO SAVEPOINT noko_definition_history; RELEASE SAVEPOINT noko_definition_history").map_err(db)?;
            Err(error)
        }
    }
}
fn canonical(value: &Value) -> Result<(String, String), StoreError> {
    let bytes = canonical_json(value).map_err(db)?;
    let digest = sha256_hex(&bytes);
    let text = String::from_utf8(bytes).map_err(db)?;
    Ok((text, digest))
}
fn parent_witness(id: VersionId, digest: &str) -> String {
    sha256_hex(format!("{id}:{digest}").as_bytes())
}

/// Return the currently selected version, if any.
pub fn head(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    tx.connection()
        .query_row(
            "SELECT version_id FROM definition_heads WHERE name=?1",
            params![name],
            |r| r.get(0),
        )
        .optional()
        .map_err(db)
}

/// List the verified ancestry of the current head, newest first.
///
/// Only the current branch is returned; the caller must bound `limit` at its
/// API boundary. Verification includes the complete ancestry, even when the
/// returned list is truncated.
pub fn history(tx: &Tx<'_>, name: &str, limit: usize) -> Result<Vec<VersionId>, StoreError> {
    let Some(current) = head(tx, name)? else {
        return Ok(Vec::new());
    };
    reconstruct(tx, current)?;
    let mut ids = Vec::new();
    let mut cursor = Some(current);
    while let Some(id) = cursor {
        if ids.len() == limit {
            break;
        }
        ids.push(id);
        cursor = tx
            .connection()
            .query_row(
                "SELECT parent_id FROM definition_versions WHERE id=?1",
                params![id],
                |row| row.get(0),
            )
            .map_err(db)?;
    }
    Ok(ids)
}

fn ensure_owners(tx: &Tx<'_>) -> Result<(), StoreError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS definition_version_owners (version_id INTEGER PRIMARY KEY, name TEXT NOT NULL)").map_err(db)
}

fn associate(tx: &Tx<'_>, name: &str, version: VersionId) -> Result<(), StoreError> {
    tx.connection()
        .execute(
            "INSERT OR IGNORE INTO definition_version_owners(version_id,name) VALUES(?1,?2)",
            params![version, name],
        )
        .map_err(db)?;
    let owner: String = tx
        .connection()
        .query_row(
            "SELECT name FROM definition_version_owners WHERE version_id=?1",
            params![version],
            |row| row.get(0),
        )
        .map_err(db)?;
    if owner != name {
        return Err(invalid("version belongs to another workflow"));
    }
    Ok(())
}

fn verified_redo(tx: &Tx<'_>, name: &str) -> Result<Vec<VersionId>, StoreError> {
    let mut stmt = tx
        .connection()
        .prepare_cached(
            "SELECT version_id FROM definition_redo WHERE name=?1 ORDER BY position DESC",
        )
        .map_err(db)?;
    let ids = stmt
        .query_map(params![name], |row| row.get::<_, i64>(0))
        .map_err(db)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db)?;
    let mut previous = head(tx, name)?;
    for id in &ids {
        reconstruct(tx, *id)?;
        let parent: Option<i64> = tx
            .connection()
            .query_row(
                "SELECT parent_id FROM definition_versions WHERE id=?1",
                params![id],
                |row| row.get(0),
            )
            .map_err(db)?;
        if previous.is_none() || parent != previous {
            return Err(invalid("redo is not a child of head"));
        }
        previous = Some(*id);
    }
    Ok(ids)
}

// Record only provable legacy membership before a new branch clears the redo stack.
fn associate_existing(tx: &Tx<'_>, name: &str) -> Result<(), StoreError> {
    ensure_owners(tx)?;
    for id in history(tx, name, usize::MAX)? {
        associate(tx, name, id)?;
    }
    for id in verified_redo(tx, name)? {
        associate(tx, name, id)?;
    }
    Ok(())
}

/// Read a version only when it belongs to the workflow, including owned branches.
pub fn reconstruct_for(tx: &Tx<'_>, name: &str, version: VersionId) -> Result<Value, StoreError> {
    ensure_owners(tx)?;
    let owner: Option<String> = tx
        .connection()
        .query_row(
            "SELECT name FROM definition_version_owners WHERE version_id=?1",
            params![version],
            |row| row.get(0),
        )
        .optional()
        .map_err(db)?;
    if let Some(owner) = owner {
        if owner != name {
            return Err(invalid("version belongs to another workflow"));
        }
        return reconstruct(tx, version);
    }
    if history(tx, name, usize::MAX)?.contains(&version) {
        return reconstruct(tx, version);
    }
    if !verified_redo(tx, name)?.contains(&version) {
        return Err(invalid("version does not belong to workflow"));
    }
    reconstruct(tx, version)
}

fn require_head(tx: &Tx<'_>, name: &str, expected: Option<VersionId>) -> Result<(), StoreError> {
    if head(tx, name)? != expected {
        return Err(invalid("definition head conflict"));
    }
    Ok(())
}

fn ensure_revisions(tx: &Tx<'_>) -> Result<(), StoreError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS definition_revisions (name TEXT PRIMARY KEY, revision INTEGER NOT NULL)").map_err(db)
}

/// Return the durable monotonic head revision. Existing stores start at zero.
/// Invoke within the same immediate transaction as any corresponding write.
pub fn revision(tx: &Tx<'_>, name: &str) -> Result<i64, StoreError> {
    ensure_revisions(tx)?;
    Ok(tx
        .connection()
        .query_row(
            "SELECT revision FROM definition_revisions WHERE name=?1",
            params![name],
            |row| row.get(0),
        )
        .optional()
        .map_err(db)?
        .unwrap_or(0))
}

/// Fence a write against an observed monotonic revision inside an immediate transaction.
pub fn require_revision(tx: &Tx<'_>, name: &str, expected: i64) -> Result<(), StoreError> {
    if expected < 0 || revision(tx, name)? != expected {
        return Err(invalid("definition revision conflict"));
    }
    Ok(())
}

fn bump_revision(tx: &Tx<'_>, name: &str) -> Result<(), StoreError> {
    ensure_revisions(tx)?;
    let changed = tx.connection().execute("INSERT INTO definition_revisions(name,revision) VALUES(?1,1) ON CONFLICT(name) DO UPDATE SET revision=revision+1 WHERE revision < 9223372036854775807", params![name]).map_err(db)?;
    if changed != 1 {
        return Err(invalid("definition revision exhausted"));
    }
    Ok(())
}

/// Compare the head and append inside the caller's transaction. The caller must
/// start an immediate transaction before invoking this function.
pub fn commit_if_head(
    tx: &Tx<'_>,
    name: &str,
    expected: Option<VersionId>,
    value: &Value,
) -> Result<VersionId, StoreError> {
    atomic(tx, || {
        require_head(tx, name, expected)?;
        commit_inner(tx, name, value)
    })
}

/// Restore a target-owned version as a new version after checking the head.
pub fn restore_if_head(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
    version: VersionId,
) -> Result<VersionId, StoreError> {
    atomic(tx, || {
        require_head(tx, name, Some(expected))?;
        let value = reconstruct_for(tx, name, version)?;
        commit_inner(tx, name, &value)
    })
}

/// Move to the verified parent after checking the head.
pub fn undo_if_head(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || {
        require_head(tx, name, Some(expected))?;
        undo_inner(tx, name)
    })
}

/// Move to the verified redo entry after checking the head.
pub fn redo_if_head(
    tx: &Tx<'_>,
    name: &str,
    expected: VersionId,
) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || {
        require_head(tx, name, Some(expected))?;
        redo_inner(tx, name)
    })
}

/// Verify every link and digest in the ancestry before returning the requested value.
pub fn reconstruct(tx: &Tx<'_>, version: VersionId) -> Result<Value, StoreError> {
    let mut cursor = Some(version);
    let mut seen = HashSet::new();
    let mut result = None;
    let mut expected_digest: Option<String> = None;
    while let Some(id) = cursor {
        if !seen.insert(id) {
            return Err(invalid("cycle in version ancestry"));
        }
        let row: Option<(Option<i64>, Option<String>, String, String)> = tx
            .connection()
            .query_row(
                "SELECT parent_id, parent_digest, document, digest FROM definition_versions WHERE id=?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(db)?;
        let (parent, parent_digest, document, digest) =
            row.ok_or_else(|| invalid("missing version link"))?;
        let value: Value =
            serde_json::from_str(&document).map_err(|_| invalid("invalid version document"))?;
        if canonical(&value)?.1 != digest
            || expected_digest
                .as_ref()
                .is_some_and(|expected| expected != &parent_witness(id, &digest))
        {
            return Err(StoreError::DigestMismatch);
        }
        if parent.is_some() != parent_digest.is_some() {
            return Err(invalid("invalid parent witness"));
        }
        if result.is_none() {
            result = Some(value);
        }
        cursor = parent;
        expected_digest = parent_digest;
    }
    result.ok_or_else(|| invalid("missing version"))
}

/// Append a full canonical version and select it as the stored head.
pub fn commit(tx: &Tx<'_>, name: &str, value: &Value) -> Result<VersionId, StoreError> {
    atomic(tx, || commit_inner(tx, name, value))
}
pub use crate::workflows::history_bridge::{
    commit_with_catalog, redo_with_catalog, restore_with_catalog, undo_with_catalog,
};

fn commit_inner(tx: &Tx<'_>, name: &str, value: &Value) -> Result<VersionId, StoreError> {
    crate::workflows::history_bridge::enforce_catalog_write_guard(tx, name)?;
    associate_existing(tx, name)?;
    let old = head(tx, name)?;
    let parent_digest = old
        .map(|id| reconstruct(tx, id).and_then(|v| canonical(&v).map(|v| parent_witness(id, &v.1))))
        .transpose()?;
    let (document, digest) = canonical(value)?;
    let conn = tx.connection();
    conn.execute(
        "INSERT INTO definition_versions(parent_id, parent_digest, document, digest) VALUES(?1, ?2, ?3, ?4)",
        params![old, parent_digest, document, digest],
    )
    .map_err(db)?;
    let id = conn.last_insert_rowid();
    associate(tx, name, id)?;
    conn.execute("INSERT INTO definition_heads(name,version_id) VALUES(?1,?2) ON CONFLICT(name) DO UPDATE SET version_id=excluded.version_id", params![name,id]).map_err(db)?;
    conn.execute("DELETE FROM definition_redo WHERE name=?1", params![name])
        .map_err(db)?;
    bump_revision(tx, name)?;
    Ok(id)
}

/// Move the head to its verified parent, preserving the redo stack.
pub fn undo(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || undo_inner(tx, name))
}
fn undo_inner(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    crate::workflows::history_bridge::enforce_catalog_write_guard(tx, name)?;
    let Some(id) = head(tx, name)? else {
        return Ok(None);
    };
    reconstruct(tx, id)?;
    let parent: Option<i64> = tx
        .connection()
        .query_row(
            "SELECT parent_id FROM definition_versions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )
        .map_err(db)?;
    let Some(parent) = parent else {
        return Ok(None);
    };
    let conn = tx.connection();
    conn.execute("INSERT INTO definition_redo(name,position,version_id) SELECT ?1, COALESCE(MAX(position),0)+1, ?2 FROM definition_redo WHERE name=?1", params![name,id]).map_err(db)?;
    conn.execute(
        "UPDATE definition_heads SET version_id=?2 WHERE name=?1",
        params![name, parent],
    )
    .map_err(db)?;
    bump_revision(tx, name)?;
    Ok(Some(parent))
}

/// Restore the most recently undone version.
pub fn redo(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || redo_inner(tx, name))
}
fn redo_inner(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    crate::workflows::history_bridge::enforce_catalog_write_guard(tx, name)?;
    let row: Option<(i64,i64)> = tx.connection().query_row("SELECT position,version_id FROM definition_redo WHERE name=?1 ORDER BY position DESC LIMIT 1", params![name], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(db)?;
    let Some((position, id)) = row else {
        return Ok(None);
    };
    reconstruct(tx, id)?;
    let parent: Option<i64> = tx
        .connection()
        .query_row(
            "SELECT parent_id FROM definition_versions WHERE id=?1",
            params![id],
            |r| r.get(0),
        )
        .map_err(db)?;
    if parent != head(tx, name)? {
        return Err(invalid("redo is not a child of head"));
    }
    tx.connection()
        .execute(
            "UPDATE definition_heads SET version_id=?2 WHERE name=?1",
            params![name, id],
        )
        .map_err(db)?;
    tx.connection()
        .execute(
            "DELETE FROM definition_redo WHERE name=?1 AND position=?2",
            params![name, position],
        )
        .map_err(db)?;
    bump_revision(tx, name)?;
    Ok(Some(id))
}

/// One structural change at a JSON Pointer path.
#[derive(Debug, Clone, PartialEq)]
pub struct JsonChange {
    /// Escaped JSON Pointer to the changed value.
    pub path: String,
    /// Previous value, absent for additions.
    pub before: Option<Value>,
    /// Current value, absent for removals.
    pub after: Option<Value>,
}

/// Compare two verified versions by recursively comparing object members.
pub fn diff(tx: &Tx<'_>, left: VersionId, right: VersionId) -> Result<Vec<JsonChange>, StoreError> {
    fn visit(
        path: &str,
        before: Option<&Value>,
        after: Option<&Value>,
        changes: &mut Vec<JsonChange>,
    ) {
        if before == after {
            return;
        }
        if let (Some(Value::Object(a)), Some(Value::Object(b))) = (before, after) {
            let keys: BTreeSet<_> = a.keys().chain(b.keys()).collect();
            for key in keys {
                let escaped = key.replace('~', "~0").replace('/', "~1");
                visit(
                    &format!("{path}/{escaped}"),
                    a.get(key),
                    b.get(key),
                    changes,
                );
            }
        } else {
            changes.push(JsonChange {
                path: path.to_owned(),
                before: before.cloned(),
                after: after.cloned(),
            });
        }
    }
    let before = reconstruct(tx, left)?;
    let after = reconstruct(tx, right)?;
    let mut changes = Vec::new();
    visit("", Some(&before), Some(&after), &mut changes);
    Ok(changes)
}

// Pins without legacy ownership can protect any workflow, so invalidate all
// live workflow generations conservatively whenever the pin set changes.
fn bump_all_revisions(tx: &Tx<'_>) -> Result<(), StoreError> {
    let mut stmt = tx
        .connection()
        .prepare_cached("SELECT name FROM definition_heads")
        .map_err(db)?;
    let names = stmt
        .query_map([], |row| row.get::<_, String>(0))
        .map_err(db)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db)?;
    drop(stmt);
    for name in names {
        bump_revision(tx, &name)?;
    }
    Ok(())
}

/// Pin a verified version for a session.
pub fn pin_version(tx: &Tx<'_>, session: &str, version: VersionId) -> Result<(), StoreError> {
    atomic(tx, || {
        reconstruct(tx, version)?;
        let changed = tx
            .connection()
            .execute(
                "INSERT OR IGNORE INTO definition_pins(session_id,version_id) VALUES(?1,?2)",
                params![session, version],
            )
            .map_err(db)?;
        if changed != 0 {
            bump_all_revisions(tx)?;
        }
        Ok(())
    })
}

/// Remove a session pin.
pub fn unpin_version(tx: &Tx<'_>, session: &str, version: VersionId) -> Result<(), StoreError> {
    atomic(tx, || {
        let changed = tx
            .connection()
            .execute(
                "DELETE FROM definition_pins WHERE session_id=?1 AND version_id=?2",
                params![session, version],
            )
            .map_err(db)?;
        if changed != 0 {
            bump_all_revisions(tx)?;
        }
        Ok(())
    })
}

/// Retain explicitly requested versions, all heads, redo entries and session pins.
/// Survivors are verified before mutation and reconnected to retained ancestors.
pub fn retain_versions(tx: &Tx<'_>, requested: &[VersionId]) -> Result<usize, StoreError> {
    atomic(tx, || retain_versions_inner(tx, requested))
}
fn retain_versions_inner(tx: &Tx<'_>, requested: &[VersionId]) -> Result<usize, StoreError> {
    ensure_owners(tx)?;
    ensure_lifecycle(tx)?;
    let conn = tx.connection();
    let mut keep: BTreeSet<i64> = requested.iter().copied().collect();
    for sql in [
        "SELECT version_id FROM definition_heads",
        "SELECT version_id FROM definition_redo",
        "SELECT version_id FROM definition_pins",
        "SELECT version_id FROM definition_source_baselines",
    ] {
        let mut stmt = conn.prepare_cached(sql).map_err(db)?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0)).map_err(db)?;
        for row in rows {
            keep.insert(row.map_err(db)?);
        }
    }
    for id in &keep {
        reconstruct(tx, *id)?;
    }
    let mut stmt = conn
        .prepare_cached("SELECT id,parent_id FROM definition_versions")
        .map_err(db)?;
    let rows = stmt
        .query_map([], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, Option<i64>>(1)?))
        })
        .map_err(db)?;
    let all: Vec<_> = rows.collect::<Result<_, _>>().map_err(db)?;
    drop(stmt);
    let parents: HashMap<_, _> = all.iter().copied().collect();
    for (id, parent) in &all {
        if keep.contains(id) && parent.is_some_and(|p| !keep.contains(&p)) {
            let mut ancestor = *parent;
            while let Some(candidate) = ancestor {
                if keep.contains(&candidate) {
                    break;
                }
                ancestor = *parents
                    .get(&candidate)
                    .ok_or_else(|| invalid("missing retained ancestor"))?;
            }
            let witness = ancestor
                .map(|candidate| {
                    reconstruct(tx, candidate).and_then(|value| {
                        canonical(&value).map(|(_, digest)| parent_witness(candidate, &digest))
                    })
                })
                .transpose()?;
            conn.execute(
                "UPDATE definition_versions SET parent_id=?2, parent_digest=?3 WHERE id=?1",
                params![id, ancestor, witness],
            )
            .map_err(db)?;
        }
    }
    let mut deleted = 0;
    for (id, _) in all {
        if !keep.contains(&id) {
            conn.execute(
                "DELETE FROM definition_version_owners WHERE version_id=?1",
                params![id],
            )
            .map_err(db)?;
            deleted += conn
                .execute("DELETE FROM definition_versions WHERE id=?1", params![id])
                .map_err(db)?;
        }
    }
    if deleted != 0 {
        bump_all_revisions(tx)?;
    }
    Ok(deleted)
}

/// Retain the newest requested number of versions in addition to protected versions.
pub fn apply_retention(tx: &Tx<'_>, count: usize) -> Result<usize, StoreError> {
    let mut stmt = tx
        .connection()
        .prepare_cached("SELECT id FROM definition_versions ORDER BY id DESC LIMIT ?1")
        .map_err(db)?;
    let limit = i64::try_from(count).map_err(db)?;
    let ids = stmt
        .query_map(params![limit], |r| r.get(0))
        .map_err(db)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db)?;
    retain_versions(tx, &ids)
}

#[cfg(test)]
#[path = "definition_history_tests.rs"]
mod tests;
