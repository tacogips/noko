#![forbid(unsafe_code)]
//! Workflow-scoped memory records, stored alongside legacy entries.
use super::{MemoryError, MemoryId, MemoryStore};
use noko_regexpx::{RegexOptions, Regexpx};
use noko_sqlitex::turso::{OptionalExtension, TransactionBehavior, Txn, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub(super) fn canonical_payload(value: &Value) -> Result<String, serde_json::Error> {
    let mut value = value.clone();
    value.sort_all_objects();
    serde_json::to_string(&value)
}

/// A durable workflow memory record.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MemoryRecord {
    pub record_id: i64,
    pub memory_id: String,
    pub workflow_id: String,
    pub node_id: Option<String>,
    pub registered_at: String,
    pub tags: Vec<String>,
    pub related_record_ids: Vec<i64>,
    pub files: Vec<Value>,
    pub payload: Value,
}

/// Authored fields of a new or updated record.
#[derive(Clone, Debug)]
pub struct RecordInput {
    pub node_id: Option<String>,
    pub tags: Vec<String>,
    pub related_record_ids: Vec<i64>,
    pub files: Option<Vec<Value>>,
    pub payload: Value,
}

/// Limits and filters for a workflow-scoped query.
pub struct RecordQuery<'a> {
    pub workflow_id: &'a str,
    pub node_id: Option<&'a str>,
    pub patterns: &'a [String],
    pub tags: &'a [String],
    pub related_record_ids: &'a [i64],
    pub limit: usize,
    pub max_payload_bytes: usize,
    pub limits: RecordQueryLimits,
}

/// Host-selected limits, bounded by the implementation's absolute ceilings.
#[derive(Clone, Copy, Debug)]
pub struct RecordQueryLimits {
    pub max_patterns: usize,
    pub max_pattern_bytes: usize,
    pub max_haystack_bytes: usize,
    pub max_scan_rows: usize,
    pub max_scan_bytes: usize,
    pub backtrack_limit: usize,
}
impl Default for RecordQueryLimits {
    fn default() -> Self {
        Self {
            max_patterns: 32,
            max_pattern_bytes: 1024,
            max_haystack_bytes: 1_000_000,
            max_scan_rows: 1000,
            max_scan_bytes: 10_000_000,
            backtrack_limit: 1_000_000,
        }
    }
}

const NODE_QUERY: &str = "
    SELECT e.id,octet_length(e.data),octet_length(d.tags),octet_length(d.related_ids),
           octet_length(d.files),coalesce(octet_length(d.node_id),0),octet_length(d.registered_at)
    FROM memory_record_lookup l INDEXED BY memory_record_lookup_node
    CROSS JOIN memory_entries e ON e.id=l.entry_id
    CROSS JOIN memory_record_details d ON d.entry_id=l.entry_id
    WHERE l.workflow_id=?1 AND l.node_id=?2 AND (?4 IS NULL OR l.entry_id=?4)
    ORDER BY l.registered_at DESC,l.entry_id DESC LIMIT ?3";
const WORKFLOW_QUERY: &str = "
    SELECT e.id,octet_length(e.data),octet_length(d.tags),octet_length(d.related_ids),
           octet_length(d.files),coalesce(octet_length(d.node_id),0),octet_length(d.registered_at)
    FROM memory_record_lookup l INDEXED BY memory_record_lookup_workflow
    CROSS JOIN memory_entries e ON e.id=l.entry_id
    CROSS JOIN memory_record_details d ON d.entry_id=l.entry_id
    WHERE l.workflow_id=?1 AND (?4 IS NULL OR l.entry_id=?4)
    ORDER BY l.registered_at DESC,l.entry_id DESC LIMIT ?3";

pub(super) fn schema(tx: &Txn<'_>) -> Result<(), MemoryError> {
    tx.execute_batch("CREATE TABLE IF NOT EXISTS memory_record_details (entry_id INTEGER PRIMARY KEY REFERENCES memory_entries(id), node_id TEXT, registered_at TEXT NOT NULL, tags TEXT NOT NULL, related_ids TEXT NOT NULL, files TEXT NOT NULL)")?;
    let lookup_exists = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='memory_record_lookup')",
        (),
        |row| row.get::<_, i64>(0),
    )? != 0;
    if !lookup_exists {
        // The transaction makes table creation and the one-time legacy backfill atomic.
        tx.execute_batch(
            "CREATE TABLE memory_record_lookup (entry_id INTEGER PRIMARY KEY REFERENCES memory_entries(id), workflow_id TEXT NOT NULL, node_id TEXT, registered_at TEXT NOT NULL);
             INSERT INTO memory_record_lookup SELECT e.id,e.workflow_id,d.node_id,d.registered_at FROM memory_entries e JOIN memory_record_details d ON d.entry_id=e.id;
             CREATE INDEX memory_record_lookup_workflow ON memory_record_lookup(workflow_id,registered_at DESC,entry_id DESC);
             CREATE INDEX memory_record_lookup_node ON memory_record_lookup(workflow_id,node_id,registered_at DESC,entry_id DESC);",
        )?;
    }
    Ok(())
}

fn validate_links(tx: &Txn<'_>, workflow: &str, ids: &[i64]) -> Result<(), MemoryError> {
    for id in ids {
        if *id <= 0
            || tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM memory_entries WHERE id=?1 AND workflow_id=?2)",
                params![id, workflow],
                |row| row.get::<_, i64>(0),
            )? == 0
        {
            return Err(MemoryError::InvalidId);
        }
    }
    Ok(())
}

impl MemoryStore<'_> {
    /// Save one record and its metadata in the same transaction.
    pub fn save_record(
        &self,
        id: &MemoryId,
        workflow: &str,
        input: &RecordInput,
    ) -> Result<MemoryRecord, MemoryError> {
        let mut conn = self.open(id, true)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        schema(&tx)?;
        validate_links(&tx, workflow, &input.related_record_ids)?;
        let timestamp = self.clock.now().to_rfc3339();
        tx.execute(
            "INSERT INTO memory_entries(workflow_id,data) VALUES(?1,?2)",
            params![workflow, canonical_payload(&input.payload)?],
        )?;
        let record_id = tx.connection().last_insert_rowid();
        let files = input.files.clone().unwrap_or_default();
        tx.execute(
            "INSERT INTO memory_record_details VALUES(?1,?2,?3,?4,?5,?6)",
            params![
                record_id,
                input.node_id,
                timestamp,
                serde_json::to_string(&input.tags)?,
                serde_json::to_string(&input.related_record_ids)?,
                serde_json::to_string(&files)?
            ],
        )?;
        tx.execute(
            "INSERT INTO memory_record_lookup(entry_id,workflow_id,node_id,registered_at) VALUES(?1,?2,?3,?4)",
            params![record_id, workflow, input.node_id, timestamp],
        )?;
        let record = MemoryRecord {
            record_id,
            memory_id: id.as_str().into(),
            workflow_id: workflow.into(),
            node_id: input.node_id.clone(),
            registered_at: timestamp,
            tags: input.tags.clone(),
            related_record_ids: input.related_record_ids.clone(),
            files,
            payload: input.payload.clone(),
        };
        super::history::append(&tx, &record)?;
        super::changes::append(
            &tx,
            record_id,
            super::MemoryChangeOp::Upsert,
            &self.clock.now().to_rfc3339(),
        )?;
        tx.commit()?;
        Ok(record)
    }

    /// Atomically update an existing record owned by the specified workflow and node.
    pub fn update_record(
        &self,
        id: &MemoryId,
        workflow: &str,
        node_scope: Option<&str>,
        record_id: i64,
        input: &RecordInput,
    ) -> Result<MemoryRecord, MemoryError> {
        let mut conn = self.open(id, false)?.ok_or(MemoryError::InvalidId)?;
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        schema(&tx)?;
        validate_links(&tx, workflow, &input.related_record_ids)?;
        let old: Option<(Option<String>, String, String, String, String)> = tx.query_row("SELECT d.node_id,d.registered_at,d.files,d.tags,d.related_ids FROM memory_entries e JOIN memory_record_details d ON d.entry_id=e.id WHERE e.id=?1 AND e.workflow_id=?2 AND (?3 IS NULL OR d.node_id=?3)", params![record_id, workflow, node_scope], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional()?;
        let (node_id, registered_at, old_files, old_tags, old_related) =
            old.ok_or(MemoryError::InvalidId)?;
        let files = match &input.files {
            Some(files) => files.clone(),
            None => serde_json::from_str(&old_files)?,
        };
        tx.execute(
            "UPDATE memory_entries SET data=?1 WHERE id=?2",
            params![canonical_payload(&input.payload)?, record_id],
        )?;
        tx.execute(
            "UPDATE memory_record_details SET tags=?1,related_ids=?2,files=?3 WHERE entry_id=?4",
            params![
                serde_json::to_string(&input.tags)?,
                serde_json::to_string(&input.related_record_ids)?,
                serde_json::to_string(&files)?,
                record_id
            ],
        )?;
        let metadata_changed = serde_json::from_str::<Vec<String>>(&old_tags)? != input.tags
            || serde_json::from_str::<Vec<i64>>(&old_related)? != input.related_record_ids
            || serde_json::from_str::<Vec<Value>>(&old_files)? != files;
        super::snapshot::record_updated(
            &tx,
            record_id,
            &canonical_payload(&input.payload)?,
            metadata_changed,
        )?;
        let record = MemoryRecord {
            record_id,
            memory_id: id.as_str().into(),
            workflow_id: workflow.into(),
            node_id,
            registered_at,
            tags: input.tags.clone(),
            related_record_ids: input.related_record_ids.clone(),
            files,
            payload: input.payload.clone(),
        };
        super::history::append(&tx, &record)?;
        super::changes::append(
            &tx,
            record_id,
            super::MemoryChangeOp::Upsert,
            &self.clock.now().to_rfc3339(),
        )?;
        tx.commit()?;
        Ok(record)
    }

    /// Read at most the supplied limits, restricted to one workflow.
    pub fn query_records(
        &self,
        id: &MemoryId,
        query: &RecordQuery<'_>,
    ) -> Result<Vec<MemoryRecord>, MemoryError> {
        self.query_records_inner(id, query, None)
    }

    /// Query one record while applying all normal workflow and content filters.
    pub fn query_record_by_id(
        &self,
        id: &MemoryId,
        query: &RecordQuery<'_>,
        record_id: i64,
    ) -> Result<Vec<MemoryRecord>, MemoryError> {
        if record_id <= 0 {
            return Err(MemoryError::InvalidId);
        }
        self.query_records_inner(id, query, Some(record_id))
    }

    fn query_records_inner(
        &self,
        id: &MemoryId,
        query: &RecordQuery<'_>,
        record_id: Option<i64>,
    ) -> Result<Vec<MemoryRecord>, MemoryError> {
        if query.limit == 0
            || query.limit > 100
            || query.max_payload_bytes == 0
            || query.max_payload_bytes > 1_000_000
        {
            return Err(MemoryError::InvalidId);
        }
        let limits = query.limits;
        if limits.max_patterns > 32
            || limits.max_pattern_bytes == 0
            || limits.max_pattern_bytes > 1024
            || limits.max_haystack_bytes == 0
            || limits.max_haystack_bytes > 1_000_000
            || limits.max_scan_rows == 0
            || limits.max_scan_rows > 1000
            || limits.max_scan_bytes == 0
            || limits.max_scan_bytes > 10_000_000
            || limits.backtrack_limit == 0
            || limits.backtrack_limit > 1_000_000
        {
            return Err(MemoryError::Query("invalid query limits".into()));
        }
        if query.patterns.len() > limits.max_patterns
            || query
                .patterns
                .iter()
                .any(|pattern| pattern.len() > limits.max_pattern_bytes)
        {
            return Err(MemoryError::Query("pattern limit exceeded".into()));
        }
        let patterns = query
            .patterns
            .iter()
            .map(|pattern| {
                Regexpx::compile(
                    pattern,
                    RegexOptions {
                        backtrack_limit: limits.backtrack_limit,
                        ..RegexOptions::default()
                    },
                )
                .map_err(|error| MemoryError::Query(error.to_string()))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let Some(mut conn) = self.open(id, false)? else {
            return Ok(Vec::new());
        };
        // Commit migration separately, including when a later query exceeds its budget.
        {
            let migration = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            schema(&migration)?;
            migration.commit()?;
        }
        let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut records = Vec::new();
        let mut scan_remaining = limits.max_scan_bytes;
        {
            let sql = if query.node_id.is_some() {
                NODE_QUERY
            } else {
                WORKFLOW_QUERY
            };
            let mut stmt = tx.prepare(sql)?;
            let scan_limit = i64::try_from(limits.max_scan_rows)
                .unwrap_or(i64::MAX - 1)
                .saturating_add(1);
            let mut rows = stmt.query(params![
                query.workflow_id,
                query.node_id,
                scan_limit,
                record_id
            ])?;
            // Keep oversized values out of the result rows by fetching contents separately
            // after the length-only query admits them. Both statements share the snapshot.
            let mut load = tx.prepare(
                "SELECT d.node_id,d.registered_at,d.tags,d.related_ids,d.files,e.data
                 FROM memory_entries e
                 JOIN memory_record_details d ON d.entry_id=e.id
                 JOIN memory_record_lookup l ON l.entry_id=e.id
                 WHERE e.id=?1 AND e.workflow_id=l.workflow_id
                   AND d.node_id IS l.node_id AND d.registered_at=l.registered_at",
            )?;
            let mut scanned = 0;
            while let Some(row) = rows.next()? {
                scanned += 1;
                if scanned > limits.max_scan_rows {
                    return Err(MemoryError::Query("scan limit exceeded".into()));
                }
                let id_value: i64 = row.get(0)?;
                let mut row_size = 0usize;
                for index in 1..=6 {
                    let size: i64 = row.get(index)?;
                    let size = usize::try_from(size)
                        .map_err(|_| MemoryError::Query("scan limit exceeded".into()))?;
                    row_size = row_size
                        .checked_add(size)
                        .ok_or_else(|| MemoryError::Query("scan limit exceeded".into()))?;
                }
                if row_size > 1_000_000 || row_size > scan_remaining {
                    return Err(MemoryError::Query("scan limit exceeded".into()));
                }
                scan_remaining -= row_size;
                let mut content_rows = load.query(params![id_value])?;
                let content = content_rows
                    .next()?
                    .ok_or_else(|| MemoryError::Query("record lookup is inconsistent".into()))?;
                let tags: Vec<String> = serde_json::from_str(&content.get::<_, String>(2)?)?;
                let related: Vec<i64> = serde_json::from_str(&content.get::<_, String>(3)?)?;
                if (!query.tags.is_empty() && !query.tags.iter().any(|v| tags.contains(v)))
                    || (!query.related_record_ids.is_empty()
                        && !query.related_record_ids.iter().any(|v| related.contains(v)))
                {
                    continue;
                }
                let payload: String = content.get(5)?;
                if payload.len() > query.max_payload_bytes
                    || payload.len() > limits.max_haystack_bytes
                {
                    return Err(MemoryError::Query("payload limit exceeded".into()));
                }
                let mut matches = patterns.is_empty();
                for pattern in &patterns {
                    if pattern
                        .is_match(&payload)
                        .map_err(|error| MemoryError::Query(error.to_string()))?
                    {
                        matches = true;
                        break;
                    }
                }
                if !matches {
                    continue;
                }
                records.push(MemoryRecord {
                    record_id: id_value,
                    memory_id: id.as_str().into(),
                    workflow_id: query.workflow_id.into(),
                    node_id: content.get(0)?,
                    registered_at: content.get(1)?,
                    tags,
                    related_record_ids: related,
                    files: serde_json::from_str(&content.get::<_, String>(4)?)?,
                    payload: serde_json::from_str(&payload)?,
                });
                if records.len() == query.limit {
                    break;
                }
            }
        }
        let now = self.clock.now().to_rfc3339();
        for record in &records {
            tx.execute(
                "INSERT INTO memory_entry_references(entry_id,referenced_at) VALUES(?1,?2)",
                params![record.record_id, now],
            )?;
        }
        tx.commit()?;
        Ok(records)
    }
}

#[cfg(test)]
mod tests {
    use super::{NODE_QUERY, WORKFLOW_QUERY, schema};
    use noko_sqlitex::turso::{Database, Null, SqliteOptions, params};

    #[test]
    fn record_queries_use_ordered_indexes_without_scans_or_sorting() {
        let opts = SqliteOptions {
            enable_wal: false,
            multiprocess_wal: false,
            require_jsonb: false,
            ..SqliteOptions::default()
        };
        let mut db =
            Database::open_in_memory(&opts, tokio_util::sync::CancellationToken::new()).unwrap();
        let conn = db.connection_mut();
        conn.execute_batch("CREATE TABLE memory_entries (id INTEGER PRIMARY KEY, workflow_id TEXT NOT NULL, data TEXT NOT NULL);").unwrap();
        let tx = conn.transaction().unwrap();
        schema(&tx).unwrap();
        for (sql, index) in [
            (WORKFLOW_QUERY, "memory_record_lookup_workflow"),
            (NODE_QUERY, "memory_record_lookup_node"),
        ] {
            let explain = format!("EXPLAIN QUERY PLAN {sql}");
            let mut stmt = tx.prepare(&explain).unwrap();
            let mut rows = if sql == NODE_QUERY {
                stmt.query(params!["workflow", "node", 1001, Null]).unwrap()
            } else {
                stmt.query(params!["workflow", Null, 1001, Null]).unwrap()
            };
            let mut details = Vec::new();
            while let Some(row) = rows.next().unwrap() {
                details.push(row.get::<_, String>(3).unwrap());
            }
            assert!(
                details
                    .iter()
                    .any(|line| line.contains("SEARCH l USING") && line.contains(index)),
                "{details:?}"
            );
            assert!(
                details
                    .iter()
                    .any(|line| line.contains("SEARCH e USING INTEGER PRIMARY KEY")),
                "{details:?}"
            );
            assert!(
                details
                    .iter()
                    .any(|line| line.contains("SEARCH d USING INTEGER PRIMARY KEY")),
                "{details:?}"
            );
            assert!(
                details
                    .iter()
                    .all(|line| !line.contains("SCAN ") && !line.contains("TEMP B-TREE")),
                "{details:?}"
            );
        }
    }
}

#[cfg(test)]
mod canonical_tests {
    use super::*;
    #[test]
    fn payload_matches_feature_off_bytes() {
        let value: Value = serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap();
        assert_eq!(
            canonical_payload(&value).unwrap(),
            r#"{"a":3,"z":{"a":2,"z":1}}"#
        );
    }
}
