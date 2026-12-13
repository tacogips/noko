//! Scoped, bounded retained-snapshot rotation.
use super::{
    MemoryError, MemoryId, MemoryStore, SHA256, TransactionBehavior, digest, invalid, params, setup,
};
use serde::Serialize;

/// Counts of retention labels removed and left live by rotation.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotRotateResult {
    pub expired: usize,
    pub removed: usize,
    pub retained: usize,
}

impl MemoryStore<'_> {
    /// Remove expired and excess retained labels in one admitted scope.
    /// Live labels are ranked by version descending, record ID descending, then label binary ascending.
    /// The latest version of each record and versions pinned in any scope are preserved.
    pub fn snapshot_rotate(
        &self,
        id: &MemoryId,
        workflow: &str,
        node: Option<&str>,
        tag: &str,
        keep: usize,
    ) -> Result<SnapshotRotateResult, MemoryError> {
        if workflow.trim().is_empty()
            || node.is_some_and(str::is_empty)
            || tag.is_empty()
            || keep > 256
        {
            return Err(invalid());
        }
        let Some(mut conn) = self.open(id, false)? else {
            return Ok(SnapshotRotateResult {
                expired: 0,
                removed: 0,
                retained: 0,
            });
        };
        let root = std::fs::canonicalize(&self.root)?;
        let identity =
            serde_json::to_vec(&(root.to_string_lossy(), id.as_str(), workflow, node, tag))?;
        let scope = digest(&SHA256, &identity)
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        setup(&tx)?;
        let now = self.clock.now().timestamp();
        let mut stmt = tx.prepare("SELECT label,record_id,version,expires_at FROM snapshot_retention WHERE scope=?1 ORDER BY version DESC,record_id DESC,label COLLATE BINARY LIMIT 257")?;
        let rows = stmt
            .query_map(params![scope], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        drop(stmt);
        if rows.len() > 256 {
            return Err(invalid());
        }
        let mut result = SnapshotRotateResult {
            expired: 0,
            removed: 0,
            retained: 0,
        };
        for (label, record, version, expires) in rows {
            if expires <= now {
                result.expired += 1;
            } else if result.retained < keep {
                result.retained += 1;
                continue;
            } else {
                result.removed += 1;
            }
            tx.execute(
                "DELETE FROM snapshot_retention WHERE scope=?1 AND label=?2",
                params![scope, label],
            )?;
            tx.execute("DELETE FROM snapshot_versions WHERE record_id=?1 AND version=?2 AND version < (SELECT max(version) FROM snapshot_versions WHERE record_id=?1) AND NOT EXISTS (SELECT 1 FROM snapshot_retention WHERE record_id=?1 AND version=?2)", params![record, version])?;
        }
        tx.commit()?;
        Ok(result)
    }
}
