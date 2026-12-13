#![forbid(unsafe_code)]
//! Atomic snapshot heads and retained revisions for workflow memory records.
mod rotate;
pub use rotate::SnapshotRotateResult;

use super::{MemoryError, MemoryId, MemoryStore, records::schema};
use noko_sqlitex::turso::{OptionalExtension, TransactionBehavior, Txn, params};
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SnapshotHead {
    pub record_id: i64,
    pub version: i64,
    pub scope: String,
}
#[derive(Clone, Debug)]
pub struct Snapshot {
    pub head: SnapshotHead,
    pub value: Value,
}
#[derive(Clone, Debug)]
pub enum SnapshotAction<'a> {
    Load,
    Commit {
        expected: Option<&'a SnapshotHead>,
        value: &'a Value,
    },
    Retain {
        expected: &'a SnapshotHead,
        label: &'a str,
        ttl: Option<i64>,
        labels: Option<&'a [String]>,
    },
    LoadRetained {
        label: &'a str,
    },
    Release {
        expected: &'a SnapshotHead,
        label: &'a str,
    },
}
#[derive(Clone, Debug)]
pub struct SnapshotResult {
    pub snapshot: Option<Snapshot>,
    pub released: Option<bool>,
}

fn invalid() -> MemoryError {
    MemoryError::Query("invalid snapshot configuration".into())
}
fn conflict() -> MemoryError {
    MemoryError::Query("snapshot head changed; reload before committing".into())
}
fn valid_label(s: &str) -> bool {
    !s.trim().is_empty() && s.len() <= 512 && !s.contains('\0')
}
fn setup(tx: &Txn<'_>) -> Result<(), MemoryError> {
    schema(tx)?;
    tx.execute_batch("CREATE TABLE IF NOT EXISTS snapshot_versions (record_id INTEGER NOT NULL REFERENCES memory_entries(id), version INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(record_id,version));
    CREATE TABLE IF NOT EXISTS snapshot_retention (scope TEXT NOT NULL, label TEXT NOT NULL, record_id INTEGER NOT NULL, version INTEGER NOT NULL, expires_at INTEGER NOT NULL, PRIMARY KEY(scope,label), FOREIGN KEY(record_id,version) REFERENCES snapshot_versions(record_id,version));")?;
    Ok(())
}
fn head(
    tx: &Txn<'_>,
    record_id: i64,
    scope: &str,
    data: &str,
) -> Result<SnapshotHead, MemoryError> {
    let version: Option<i64> = tx.query_row(
        "SELECT max(version) FROM snapshot_versions WHERE record_id=?1",
        params![record_id],
        |r| r.get(0),
    )?;
    let version = match version {
        Some(v) => v,
        None => {
            tx.execute(
                "INSERT INTO snapshot_versions VALUES(?1,1,?2)",
                params![record_id, data],
            )?;
            1
        }
    };
    Ok(SnapshotHead {
        record_id,
        version,
        scope: scope.into(),
    })
}
fn select(
    tx: &Txn<'_>,
    workflow: &str,
    node: Option<&str>,
    tag: &str,
    scope: &str,
    limit: usize,
) -> Result<Option<Snapshot>, MemoryError> {
    let row: Option<(i64,String)> = tx.query_row("SELECT e.id,e.data FROM memory_entries e JOIN memory_record_details d ON d.entry_id=e.id WHERE e.workflow_id=?1 AND (?2 IS NULL OR d.node_id=?2) AND EXISTS (SELECT 1 FROM json_each(d.tags) WHERE value=?3) ORDER BY d.registered_at DESC,e.id DESC LIMIT 1", params![workflow,node,tag], |r| Ok((r.get(0)?,r.get(1)?))).optional()?;
    row.map(|(id, data)| {
        if data.len() > limit {
            return Err(invalid());
        }
        Ok(Snapshot {
            head: head(tx, id, scope, &data)?,
            value: serde_json::from_str(&data)?,
        })
    })
    .transpose()
}
/// Keep ordinary record updates visible to an already initialized snapshot history.
pub(super) fn record_updated(
    tx: &Txn<'_>,
    id: i64,
    data: &str,
    force: bool,
) -> Result<(), MemoryError> {
    let exists = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='snapshot_versions')", (), |r| r.get::<_, i64>(0))? != 0;
    if exists {
        let previous: Option<(i64,String)> = tx.query_row("SELECT version,data FROM snapshot_versions WHERE record_id=?1 ORDER BY version DESC LIMIT 1", params![id], |r| Ok((r.get(0)?,r.get(1)?))).optional()?;
        if let Some((version, old)) = previous
            && (force || old != data)
        {
            tx.execute(
                "INSERT INTO snapshot_versions VALUES(?1,?2,?3)",
                params![id, version.checked_add(1).ok_or_else(invalid)?, data],
            )?;
        }
    }
    Ok(())
}
impl MemoryStore<'_> {
    /// Execute a snapshot operation in one SQLite transaction.
    pub fn snapshot(
        &self,
        id: &MemoryId,
        workflow: &str,
        node: Option<&str>,
        tag: &str,
        limit: usize,
        action: SnapshotAction<'_>,
    ) -> Result<SnapshotResult, MemoryError> {
        if workflow.trim().is_empty()
            || node.is_some_and(|n| n.is_empty())
            || tag.is_empty()
            || limit == 0
            || limit > 64 * 1024 * 1024
        {
            return Err(invalid());
        }
        match &action {
            SnapshotAction::LoadRetained { label } | SnapshotAction::Release { label, .. }
                if !valid_label(label) =>
            {
                return Err(invalid());
            }
            SnapshotAction::Retain {
                expected,
                label,
                ttl,
                labels,
            } => {
                if !valid_label(label)
                    || expected.record_id <= 0
                    || expected.version <= 0
                    || ttl.is_some_and(|v| !(60..=604800).contains(&v))
                    || labels.is_some_and(|ls| {
                        ls.len() > 256 || ls.iter().any(|l| !valid_label(l)) || {
                            let mut sorted = ls.to_vec();
                            sorted.sort();
                            sorted.dedup();
                            sorted.len() != ls.len()
                        }
                    })
                {
                    return Err(invalid());
                }
            }
            SnapshotAction::Release { expected, .. }
                if expected.record_id <= 0 || expected.version <= 0 =>
            {
                return Err(invalid());
            }
            SnapshotAction::Commit {
                expected: Some(expected),
                ..
            } if expected.record_id <= 0
                || expected.version <= 0
                || expected.scope.len() != 64
                || !expected
                    .scope
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) =>
            {
                return Err(invalid());
            }
            _ => {}
        }
        let creating = matches!(action, SnapshotAction::Commit { .. });
        let Some(mut conn) = self.open(id, creating)? else {
            if let SnapshotAction::Retain { expected, .. }
            | SnapshotAction::Release { expected, .. } = &action
            {
                let root = std::fs::canonicalize(&self.root).unwrap_or_else(|_| self.root.clone());
                let identity = serde_json::to_vec(&(
                    root.to_string_lossy(),
                    id.as_str(),
                    workflow,
                    node,
                    tag,
                ))?;
                let scope = digest(&SHA256, &identity)
                    .as_ref()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>();
                if expected.scope != scope {
                    return Err(invalid());
                }
                if matches!(action, SnapshotAction::Retain { .. }) {
                    return Err(conflict());
                }
            }
            return Ok(SnapshotResult {
                snapshot: None,
                released: matches!(action, SnapshotAction::Release { .. }).then_some(false),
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
        let retained = |label: &str,
                        include_expired: bool|
         -> Result<Option<Snapshot>, MemoryError> {
            let row: Option<(i64,i64,String)> = tx.query_row("SELECT r.record_id,r.version,v.data FROM snapshot_retention r JOIN snapshot_versions v ON v.record_id=r.record_id AND v.version=r.version WHERE r.scope=?1 AND r.label=?2 AND (?3 OR r.expires_at>?4)",params![scope,label,include_expired,now],|r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
            row.map(|(record_id, version, data)| {
                if data.len() > limit {
                    return Err(invalid());
                }
                Ok(Snapshot {
                    head: SnapshotHead {
                        record_id,
                        version,
                        scope: scope.clone(),
                    },
                    value: serde_json::from_str(&data)?,
                })
            })
            .transpose()
        };
        let mut result = SnapshotResult {
            snapshot: None,
            released: None,
        };
        match action {
            SnapshotAction::Load => {
                result.snapshot = select(&tx, workflow, node, tag, &scope, limit)?
            }
            SnapshotAction::LoadRetained { label } => {
                if !valid_label(label) {
                    return Err(invalid());
                }
                result.snapshot = retained(label, false)?;
            }
            SnapshotAction::Commit { expected, value } => {
                let data = super::records::canonical_payload(value)?;
                if data.len() > limit {
                    return Err(invalid());
                }
                let previous = select(&tx, workflow, node, tag, &scope, limit)?;
                if previous.as_ref().map(|s| &s.head) != expected {
                    return Err(conflict());
                }
                let record_id = if let Some(previous) = previous {
                    let rid = previous.head.record_id;
                    tx.execute(
                        "UPDATE memory_entries SET data=?1 WHERE id=?2",
                        params![data, rid],
                    )?;
                    record_updated(&tx, rid, &data, false)?;
                    rid
                } else {
                    tx.execute(
                        "INSERT INTO memory_entries(workflow_id,data) VALUES(?1,?2)",
                        params![workflow, data],
                    )?;
                    let rid = tx.connection().last_insert_rowid();
                    let timestamp = self.clock.now().to_rfc3339();
                    tx.execute(
                        "INSERT INTO memory_record_details VALUES(?1,?2,?3,?4,'[]','[]')",
                        params![rid, node, timestamp, serde_json::to_string(&[tag])?],
                    )?;
                    tx.execute(
                        "INSERT INTO memory_record_lookup VALUES(?1,?2,?3,?4)",
                        params![rid, workflow, node, timestamp],
                    )?;
                    rid
                };
                super::changes::append(
                    &tx,
                    record_id,
                    super::MemoryChangeOp::Upsert,
                    &self.clock.now().to_rfc3339(),
                )?;
                result.snapshot = Some(Snapshot {
                    head: head(&tx, record_id, &scope, &data)?,
                    value: value.clone(),
                });
            }
            SnapshotAction::Retain {
                expected,
                label,
                ttl,
                labels,
            } => {
                if !valid_label(label)
                    || expected.scope != scope
                    || ttl.is_some_and(|v| !(60..=604800).contains(&v))
                    || labels.is_some_and(|ls| {
                        ls.len() > 256 || ls.iter().any(|l| !valid_label(l)) || {
                            let mut sorted = ls.to_vec();
                            sorted.sort();
                            sorted.dedup();
                            sorted.len() != ls.len()
                        }
                    })
                {
                    return Err(invalid());
                }
                let prior: Option<(i64, i64, i64)> = tx.query_row(
                    "SELECT record_id,version,expires_at FROM snapshot_retention WHERE scope=?1 AND label=?2",
                    params![scope, label], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                ).optional()?;
                let selected = if prior.is_some_and(|(id, version, _)| {
                    (id, version) == (expected.record_id, expected.version)
                }) {
                    retained(label, true)?
                } else {
                    if prior.is_some_and(|(_, _, expires)| expires > now) {
                        return Err(conflict());
                    }
                    let current = select(&tx, workflow, node, tag, &scope, limit)?;
                    if current.as_ref().map(|s| &s.head) != Some(expected) {
                        return Err(conflict());
                    }
                    current
                };
                tx.execute(
                    "DELETE FROM snapshot_retention WHERE expires_at<=?1",
                    params![now],
                )?;
                if let Some(labels) = labels {
                    let mut stmt =
                        tx.prepare("SELECT label FROM snapshot_retention WHERE scope=?1")?;
                    let existing = stmt
                        .query_map(params![scope], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    drop(stmt);
                    for old in existing {
                        if old != label && !labels.contains(&old) {
                            tx.execute(
                                "DELETE FROM snapshot_retention WHERE scope=?1 AND label=?2",
                                params![scope, old],
                            )?;
                        }
                    }
                }
                let count: i64 =
                    tx.query_row("SELECT count(*) FROM snapshot_retention", (), |r| r.get(0))?;
                if !prior.is_some_and(|(_, _, expires)| expires > now) && count >= 256 {
                    return Err(invalid());
                }
                tx.execute("INSERT INTO snapshot_retention VALUES(?1,?2,?3,?4,?5) ON CONFLICT(scope,label) DO UPDATE SET expires_at=excluded.expires_at",params![scope,label,expected.record_id,expected.version,ttl.map_or(i64::MAX,|v| now.saturating_add(v))])?;
                result.snapshot = selected;
            }
            SnapshotAction::Release { expected, label } => {
                if !valid_label(label) || expected.scope != scope {
                    return Err(invalid());
                }
                let prior: Option<(i64, i64)> = tx.query_row(
                    "SELECT record_id,version FROM snapshot_retention WHERE scope=?1 AND label=?2",
                    params![scope, label], |r| Ok((r.get(0)?, r.get(1)?)),
                ).optional()?;
                if let Some(prior) = prior {
                    if prior != (expected.record_id, expected.version) {
                        return Err(conflict());
                    }
                    tx.execute(
                        "DELETE FROM snapshot_retention WHERE scope=?1 AND label=?2",
                        params![scope, label],
                    )?;
                    result.released = Some(true);
                } else {
                    result.released = Some(false);
                }
            }
        }
        // Keep the current generation and any pinned generations only.
        tx.execute("DELETE FROM snapshot_versions WHERE version < (SELECT max(v.version) FROM snapshot_versions v WHERE v.record_id=snapshot_versions.record_id) AND NOT EXISTS (SELECT 1 FROM snapshot_retention r WHERE r.record_id=snapshot_versions.record_id AND r.version=snapshot_versions.version)", [])?;
        tx.commit()?;
        Ok(result)
    }
}

/// One retained snapshot in a bounded scan.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotScanEntry {
    pub label: String,
    pub head: SnapshotHead,
    pub value: Value,
}

/// Pages collected from one transaction, and whether more labels exist.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SnapshotScanResult {
    pub pages: Vec<Vec<SnapshotScanEntry>>,
    pub has_more: bool,
}

impl MemoryStore<'_> {
    /// Scan retained snapshots within one scope and one SQLite transaction.
    #[allow(clippy::too_many_arguments)]
    pub fn snapshot_scan(
        &self,
        id: &MemoryId,
        workflow: &str,
        node: Option<&str>,
        tag: &str,
        page_size: usize,
        max_pages: usize,
        max_payload_bytes: usize,
    ) -> Result<SnapshotScanResult, MemoryError> {
        if workflow.trim().is_empty()
            || node.is_some_and(str::is_empty)
            || tag.is_empty()
            || !(1..=100).contains(&page_size)
            || !(1..=10).contains(&max_pages)
            || !(1..=64 * 1024 * 1024 - 4096).contains(&max_payload_bytes)
        {
            return Err(invalid());
        }
        let Some(mut conn) = self.open(id, false)? else {
            return Ok(SnapshotScanResult {
                pages: vec![],
                has_more: false,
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
        let bound = page_size * max_pages;
        let mut stmt = tx.prepare("SELECT r.label,r.record_id,r.version,v.data FROM snapshot_retention r JOIN snapshot_versions v ON v.record_id=r.record_id AND v.version=r.version WHERE r.scope=?1 AND r.expires_at>?2 ORDER BY r.label COLLATE BINARY LIMIT ?3")?;
        let mut rows = stmt.query(params![scope, now, (bound + 1) as i64])?;
        let mut pages: Vec<Vec<SnapshotScanEntry>> = Vec::new();
        let mut used = 0usize;
        let mut count = 0usize;
        let mut has_more = false;
        while let Some(row) = rows.next()? {
            if count == bound {
                has_more = true;
                break;
            }
            let label: String = row.get(0)?;
            let data: String = row.get(3)?;
            used = used
                .checked_add(label.len())
                .and_then(|n| n.checked_add(data.len()))
                .and_then(|n| n.checked_add(256))
                .ok_or_else(invalid)?;
            if used > max_payload_bytes {
                return Err(invalid());
            }
            let entry = SnapshotScanEntry {
                label,
                head: SnapshotHead {
                    record_id: row.get(1)?,
                    version: row.get(2)?,
                    scope: scope.clone(),
                },
                value: serde_json::from_str(&data)?,
            };
            if count.is_multiple_of(page_size) {
                pages.push(Vec::new());
            }
            if let Some(page) = pages.last_mut() {
                page.push(entry);
            }
            count += 1;
        }
        drop(rows);
        drop(stmt);
        tx.commit()?;
        Ok(SnapshotScanResult { pages, has_more })
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;

    #[test]
    fn snapshot_commit_persists_feature_off_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&root, &clock);
        let id = MemoryId::new("memory").unwrap();
        let value: Value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap();
        let snapshot = store
            .snapshot(
                &id,
                "flow",
                None,
                "tag",
                1000,
                SnapshotAction::Commit {
                    expected: None,
                    value: &value,
                },
            )
            .unwrap()
            .snapshot
            .unwrap();
        let conn = store.open(&id, false).unwrap().unwrap();
        let data: String = conn
            .query_row(
                "SELECT data FROM memory_entries WHERE id=?1",
                params![snapshot.head.record_id],
                |row| row.get(0),
            )
            .unwrap();
        let version_data: String = conn
            .query_row(
                "SELECT data FROM snapshot_versions WHERE record_id=?1 AND version=?2",
                params![snapshot.head.record_id, snapshot.head.version],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(data, r#"{"a":3,"z":{"a":2,"z":1}}"#);
        assert_eq!(version_data, data);
    }
}
