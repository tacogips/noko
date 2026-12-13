#![forbid(unsafe_code)]
//! Append-only record snapshots and optimistic history navigation.
use super::{MemoryError, MemoryId, MemoryStore, records::MemoryRecord};
use rusqlite::{OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

/// A record snapshot and its current optimistic revision.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RecordVersion {
    pub version: i64,
    pub revision: i64,
    pub record: MemoryRecord,
}

/// Complete selector for retiring history under an optimistic head fence.
pub struct RetirementScope<'a> {
    pub record_id: i64,
    pub workflow_id: &'a str,
    pub node_id: &'a str,
    pub tags: &'a [String],
    pub through_version: i64,
    pub expected_head_version: i64,
}

pub(super) fn migrate(tx: &Transaction<'_>, memory_id: &str) -> Result<(), MemoryError> {
    tx.execute_batch("CREATE TABLE IF NOT EXISTS memory_record_versions (record_id INTEGER NOT NULL, version INTEGER NOT NULL, parent_version INTEGER, record_json TEXT NOT NULL, PRIMARY KEY(record_id,version)); CREATE TABLE IF NOT EXISTS memory_record_version_state (record_id INTEGER PRIMARY KEY, current_version INTEGER NOT NULL, revision INTEGER NOT NULL, last_version INTEGER NOT NULL);")?;
    let mut statement = tx.prepare("SELECT e.id,e.workflow_id,d.node_id,d.registered_at,d.tags,d.related_ids,d.files,e.data FROM memory_entries e JOIN memory_record_details d ON d.entry_id=e.id")?;
    let mut rows = statement.query([])?;
    while let Some(row) = rows.next()? {
        let record = MemoryRecord {
            record_id: row.get(0)?,
            memory_id: memory_id.into(),
            workflow_id: row.get(1)?,
            node_id: row.get(2)?,
            registered_at: row.get(3)?,
            tags: serde_json::from_str(&row.get::<_, String>(4)?)?,
            related_record_ids: serde_json::from_str(&row.get::<_, String>(5)?)?,
            files: serde_json::from_str(&row.get::<_, String>(6)?)?,
            payload: serde_json::from_str(&row.get::<_, String>(7)?)?,
        };
        append(tx, &record)?;
    }
    tx.execute_batch("PRAGMA user_version=8;")?;
    Ok(())
}

pub(super) fn append(
    tx: &Transaction<'_>,
    record: &MemoryRecord,
) -> Result<RecordVersion, MemoryError> {
    let version: i64 = tx.query_row(
        "SELECT coalesce((SELECT last_version FROM memory_record_version_state WHERE record_id=?1),0)+1",
        [record.record_id],
        |r| r.get(0),
    )?;
    tx.execute(
        "INSERT INTO memory_record_versions(record_id,version,parent_version,record_json) VALUES(?1,?2,(SELECT current_version FROM memory_record_version_state WHERE record_id=?1),?3)",
        params![record.record_id, version, serde_json::to_string(record)?],
    )?;
    tx.execute("INSERT INTO memory_record_version_state VALUES(?1,?2,1,?2) ON CONFLICT(record_id) DO UPDATE SET current_version=excluded.current_version, revision=revision+1, last_version=excluded.last_version", params![record.record_id, version])?;
    let revision = tx.query_row(
        "SELECT revision FROM memory_record_version_state WHERE record_id=?1",
        [record.record_id],
        |r| r.get(0),
    )?;
    Ok(RecordVersion {
        version,
        revision,
        record: record.clone(),
    })
}

fn fetch(tx: &Transaction<'_>, record_id: i64, version: i64) -> Result<RecordVersion, MemoryError> {
    let (revision, json): (i64, String) = tx.query_row("SELECT s.revision,v.record_json FROM memory_record_versions v JOIN memory_record_version_state s ON s.record_id=v.record_id WHERE v.record_id=?1 AND v.version=?2", params![record_id,version], |r| Ok((r.get(0)?,r.get(1)?))).optional()?.ok_or(MemoryError::InvalidId)?;
    Ok(RecordVersion {
        version,
        revision,
        record: serde_json::from_str(&json)?,
    })
}
fn state(tx: &Transaction<'_>, id: i64, expected: i64) -> Result<i64, MemoryError> {
    let version: i64 = tx
        .query_row(
            "SELECT current_version FROM memory_record_version_state WHERE record_id=?1",
            [id],
            |r| r.get(0),
        )
        .optional()?
        .ok_or(MemoryError::InvalidId)?;
    if version != expected {
        return Err(MemoryError::Query("history head version conflict".into()));
    }
    Ok(version)
}
fn apply(tx: &Transaction<'_>, record: &MemoryRecord, at: &str) -> Result<(), MemoryError> {
    super::changes::append(tx, record.record_id, super::MemoryChangeOp::Upsert, at)?;
    tx.execute(
        "UPDATE memory_entries SET data=?1 WHERE id=?2",
        params![
            super::records::canonical_payload(&record.payload)?,
            record.record_id
        ],
    )?;
    tx.execute(
        "UPDATE memory_record_details SET tags=?1,related_ids=?2,files=?3 WHERE entry_id=?4",
        params![
            serde_json::to_string(&record.tags)?,
            serde_json::to_string(&record.related_record_ids)?,
            serde_json::to_string(&record.files)?,
            record.record_id
        ],
    )?;
    super::snapshot::record_updated(
        tx,
        record.record_id,
        &super::records::canonical_payload(&record.payload)?,
        true,
    )?;
    Ok(())
}
impl MemoryStore<'_> {
    /// Retire history only when the current record matches every supplied selector.
    pub fn retire_scoped(
        &self,
        id: &MemoryId,
        scope: &RetirementScope<'_>,
        dry_run: bool,
    ) -> Result<usize, MemoryError> {
        if scope.workflow_id.is_empty()
            || scope.node_id.is_empty()
            || scope.tags.is_empty()
            || scope.tags.iter().any(String::is_empty)
        {
            return Err(MemoryError::Query("incomplete retirement scope".into()));
        }
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = state(&tx, scope.record_id, scope.expected_head_version)?;
        let record = fetch(&tx, scope.record_id, current)?.record;
        if record.workflow_id != scope.workflow_id
            || record.node_id.as_deref() != Some(scope.node_id)
            || !scope.tags.iter().all(|tag| record.tags.contains(tag))
        {
            return Err(MemoryError::Query(
                "retirement scope does not match record".into(),
            ));
        }
        let count: i64 = tx.query_row("SELECT count(*) FROM memory_record_versions WHERE record_id=?1 AND version<=?2 AND version<>?3", params![scope.record_id, scope.through_version, current], |r| r.get(0))?;
        if !dry_run {
            tx.execute("DELETE FROM memory_record_versions WHERE record_id=?1 AND version<=?2 AND version<>?3", params![scope.record_id, scope.through_version, current])?;
        }
        tx.commit()?;
        Ok(count as usize)
    }
    /// List newest snapshots of a single record, applying the record filter before the limit.
    pub fn list_history(
        &self,
        id: &MemoryId,
        record_id: i64,
        limit: usize,
    ) -> Result<Vec<RecordVersion>, MemoryError> {
        self.list_history_before(id, record_id, limit, None)
    }
    /// List snapshots older than the optional exclusive version bound.
    pub fn list_history_before(
        &self,
        id: &MemoryId,
        record_id: i64,
        limit: usize,
        before_version: Option<i64>,
    ) -> Result<Vec<RecordVersion>, MemoryError> {
        if limit == 0 || limit > 1000 {
            return Err(MemoryError::InvalidId);
        }
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction()?;
        let mut stmt = tx.prepare("SELECT version FROM memory_record_versions WHERE record_id=?1 AND (?2 IS NULL OR version<?2) ORDER BY version DESC LIMIT ?3")?;
        let versions = stmt
            .query_map(params![record_id, before_version, limit as i64], |r| {
                r.get(0)
            })?
            .collect::<Result<Vec<i64>, _>>()?;
        versions
            .into_iter()
            .map(|version| fetch(&tx, record_id, version))
            .collect()
    }
    /// Read one immutable snapshot.
    pub fn show_version(
        &self,
        id: &MemoryId,
        record_id: i64,
        version: i64,
    ) -> Result<RecordVersion, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction()?;
        fetch(&tx, record_id, version)
    }
    /// Restore a snapshot as a new version if the current version matches.
    pub fn restore_version(
        &self,
        id: &MemoryId,
        record_id: i64,
        version: i64,
        expected_head_version: i64,
    ) -> Result<RecordVersion, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        state(&tx, record_id, expected_head_version)?;
        let record = fetch(&tx, record_id, version)?.record;
        apply(&tx, &record, &self.clock.now().to_rfc3339())?;
        let result = append(&tx, &record)?;
        tx.commit()?;
        Ok(result)
    }
    /// Preview or remove snapshots through a version, keeping the current snapshot.
    pub fn retire_through(
        &self,
        id: &MemoryId,
        record_id: i64,
        through: i64,
        expected_head_version: i64,
        dry_run: bool,
    ) -> Result<usize, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = state(&tx, record_id, expected_head_version)?;
        let count: i64 = tx.query_row("SELECT count(*) FROM memory_record_versions WHERE record_id=?1 AND version<=?2 AND version<>?3", params![record_id, through, current], |r| r.get(0))?;
        if !dry_run {
            tx.execute("DELETE FROM memory_record_versions WHERE record_id=?1 AND version<=?2 AND version<>?3", params![record_id, through, current])?;
        }
        tx.commit()?;
        Ok(count as usize)
    }
    /// Read the current snapshot and its revision.
    pub fn current_version(
        &self,
        id: &MemoryId,
        record_id: i64,
    ) -> Result<RecordVersion, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction()?;
        let current: i64 = tx
            .query_row(
                "SELECT current_version FROM memory_record_version_state WHERE record_id=?1",
                [record_id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(MemoryError::InvalidId)?;
        fetch(&tx, record_id, current)
    }
    /// Retain at most `keep` newest snapshots, preserving the active version.
    pub fn retire_history(
        &self,
        id: &MemoryId,
        record_id: i64,
        keep: usize,
    ) -> Result<usize, MemoryError> {
        if keep == 0 || keep > 1000 {
            return Err(MemoryError::InvalidId);
        }
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let changed = tx.execute("DELETE FROM memory_record_versions WHERE record_id=?1 AND version NOT IN (SELECT current_version FROM memory_record_version_state WHERE record_id=?1) AND version NOT IN (SELECT version FROM memory_record_versions WHERE record_id=?1 ORDER BY version DESC LIMIT ?2)",params![record_id,keep as i64])?;
        tx.commit()?;
        Ok(changed)
    }
    fn move_version(
        &self,
        id: &MemoryId,
        record_id: i64,
        expected: i64,
        undo: bool,
    ) -> Result<RecordVersion, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let current = state(&tx, record_id, expected)?;
        let sql = if undo {
            "SELECT parent_version FROM memory_record_versions WHERE record_id=?1 AND version=?2"
        } else {
            "SELECT max(version) FROM memory_record_versions WHERE record_id=?1 AND parent_version=?2"
        };
        let version: Option<i64> = tx.query_row(sql, params![record_id, current], |r| r.get(0))?;
        let mut result = fetch(&tx, record_id, version.ok_or(MemoryError::InvalidId)?)?;
        apply(&tx, &result.record, &self.clock.now().to_rfc3339())?;
        tx.execute("UPDATE memory_record_version_state SET current_version=?1,revision=revision+1 WHERE record_id=?2",params![result.version,record_id])?;
        result.revision += 1;
        tx.commit()?;
        Ok(result)
    }
    /// Move to the preceding version with an optimistic head version check.
    pub fn undo(
        &self,
        id: &MemoryId,
        record_id: i64,
        expected_head_version: i64,
    ) -> Result<RecordVersion, MemoryError> {
        self.move_version(id, record_id, expected_head_version, true)
    }
    /// Move to the next version with an optimistic head version check.
    pub fn redo(
        &self,
        id: &MemoryId,
        record_id: i64,
        expected_head_version: i64,
    ) -> Result<RecordVersion, MemoryError> {
        self.move_version(id, record_id, expected_head_version, false)
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    use crate::store::records::RecordInput;

    #[test]
    fn history_restore_persists_feature_off_bytes() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let clock = noko_clock::SystemClock;
        let store = MemoryStore::new(&root, &clock);
        let id = MemoryId::new("memory").unwrap();
        let mut input = RecordInput {
            node_id: None,
            tags: vec!["tag".into()],
            related_record_ids: vec![],
            files: None,
            payload: serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap(),
        };
        let record = store.save_record(&id, "flow", &input).unwrap();
        store
            .snapshot(
                &id,
                "flow",
                None,
                "tag",
                1000,
                super::super::snapshot::SnapshotAction::Load,
            )
            .unwrap()
            .snapshot
            .unwrap();
        input.payload = serde_json::json!(0);
        store
            .update_record(&id, "flow", None, record.record_id, &input)
            .unwrap();
        store.restore_version(&id, record.record_id, 1, 2).unwrap();
        let conn = store.open(&id, false).unwrap().unwrap();
        let data: String = conn
            .query_row(
                "SELECT data FROM memory_entries WHERE id=?1",
                [record.record_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(data, r#"{"a":3,"z":{"a":2,"z":1}}"#);
        let snapshot_data: String = conn
            .query_row(
                "SELECT data FROM snapshot_versions WHERE record_id=?1 ORDER BY version DESC LIMIT 1",
                [record.record_id],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(snapshot_data, data);
    }
}
