//! SQLite-local, caller-transaction-scoped definition history.
use std::collections::{BTreeSet, HashSet};

use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::store::StoreError;
use rusqlite::{OptionalExtension, params};
use serde_json::Value;

use crate::tx::Tx;

pub(crate) const SCHEMA: &str = r"
CREATE TABLE IF NOT EXISTS definition_versions (
 id INTEGER PRIMARY KEY AUTOINCREMENT, parent_id INTEGER, parent_digest TEXT, document TEXT NOT NULL, digest TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS definition_heads (name TEXT PRIMARY KEY, version_id INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS definition_redo (name TEXT NOT NULL, position INTEGER NOT NULL, version_id INTEGER NOT NULL, PRIMARY KEY(name, position));
CREATE TABLE IF NOT EXISTS definition_pins (session_id TEXT NOT NULL, version_id INTEGER NOT NULL, PRIMARY KEY(session_id, version_id));
";

/// Persistent version identifier, stable even after retention.
pub type VersionId = i64;

fn db(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}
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
            [name],
            |r| r.get(0),
        )
        .optional()
        .map_err(db)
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
                [id],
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
fn commit_inner(tx: &Tx<'_>, name: &str, value: &Value) -> Result<VersionId, StoreError> {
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
    conn.execute("INSERT INTO definition_heads(name,version_id) VALUES(?1,?2) ON CONFLICT(name) DO UPDATE SET version_id=excluded.version_id", params![name,id]).map_err(db)?;
    conn.execute("DELETE FROM definition_redo WHERE name=?1", [name])
        .map_err(db)?;
    Ok(id)
}

/// Move the head to its verified parent, preserving the redo stack.
pub fn undo(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || undo_inner(tx, name))
}
fn undo_inner(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    let Some(id) = head(tx, name)? else {
        return Ok(None);
    };
    reconstruct(tx, id)?;
    let parent: Option<i64> = tx
        .connection()
        .query_row(
            "SELECT parent_id FROM definition_versions WHERE id=?1",
            [id],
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
    Ok(Some(parent))
}

/// Restore the most recently undone version.
pub fn redo(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    atomic(tx, || redo_inner(tx, name))
}
fn redo_inner(tx: &Tx<'_>, name: &str) -> Result<Option<VersionId>, StoreError> {
    let row: Option<(i64,i64)> = tx.connection().query_row("SELECT position,version_id FROM definition_redo WHERE name=?1 ORDER BY position DESC LIMIT 1", [name], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(db)?;
    let Some((position, id)) = row else {
        return Ok(None);
    };
    reconstruct(tx, id)?;
    let parent: Option<i64> = tx
        .connection()
        .query_row(
            "SELECT parent_id FROM definition_versions WHERE id=?1",
            [id],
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

/// Pin a verified version for a session.
pub fn pin_version(tx: &Tx<'_>, session: &str, version: VersionId) -> Result<(), StoreError> {
    reconstruct(tx, version)?;
    tx.connection()
        .execute(
            "INSERT OR IGNORE INTO definition_pins(session_id,version_id) VALUES(?1,?2)",
            params![session, version],
        )
        .map_err(db)?;
    Ok(())
}

/// Remove a session pin.
pub fn unpin_version(tx: &Tx<'_>, session: &str, version: VersionId) -> Result<(), StoreError> {
    tx.connection()
        .execute(
            "DELETE FROM definition_pins WHERE session_id=?1 AND version_id=?2",
            params![session, version],
        )
        .map_err(db)?;
    Ok(())
}

/// Retain explicitly requested versions, all heads, redo entries and session pins.
/// Survivors are verified before mutation and detached from removed ancestors.
pub fn retain_versions(tx: &Tx<'_>, requested: &[VersionId]) -> Result<usize, StoreError> {
    atomic(tx, || retain_versions_inner(tx, requested))
}
fn retain_versions_inner(tx: &Tx<'_>, requested: &[VersionId]) -> Result<usize, StoreError> {
    let conn = tx.connection();
    let mut keep: BTreeSet<i64> = requested.iter().copied().collect();
    for sql in [
        "SELECT version_id FROM definition_heads",
        "SELECT version_id FROM definition_redo",
        "SELECT version_id FROM definition_pins",
    ] {
        let mut stmt = conn.prepare(sql).map_err(db)?;
        let rows = stmt.query_map([], |r| r.get::<_, i64>(0)).map_err(db)?;
        for row in rows {
            keep.insert(row.map_err(db)?);
        }
    }
    for id in &keep {
        reconstruct(tx, *id)?;
    }
    let mut stmt = conn
        .prepare("SELECT id,parent_id FROM definition_versions")
        .map_err(db)?;
    let rows = stmt
        .query_map([], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, Option<i64>>(1)?))
        })
        .map_err(db)?;
    let all: Vec<_> = rows.collect::<Result<_, _>>().map_err(db)?;
    drop(stmt);
    for (id, parent) in &all {
        if keep.contains(id) && parent.is_some_and(|p| !keep.contains(&p)) {
            conn.execute(
                "UPDATE definition_versions SET parent_id=NULL, parent_digest=NULL WHERE id=?1",
                [id],
            )
            .map_err(db)?;
        }
    }
    let mut deleted = 0;
    for (id, _) in all {
        if !keep.contains(&id) {
            deleted += conn
                .execute("DELETE FROM definition_versions WHERE id=?1", [id])
                .map_err(db)?;
        }
    }
    Ok(deleted)
}

/// Retain the newest requested number of versions in addition to protected versions.
pub fn apply_retention(tx: &Tx<'_>, count: usize) -> Result<usize, StoreError> {
    let mut stmt = tx
        .connection()
        .prepare("SELECT id FROM definition_versions ORDER BY id DESC LIMIT ?1")
        .map_err(db)?;
    let limit = i64::try_from(count).map_err(db)?;
    let ids = stmt
        .query_map([limit], |r| r.get(0))
        .map_err(db)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(db)?;
    retain_versions(tx, &ids)
}

#[cfg(test)]
#[path = "definition_history_tests.rs"]
mod tests;
