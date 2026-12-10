//! Joint projection of all specialist tables into the modeled row fields.
use super::*;
use crate::storediff::{CanonValue, LogicalRow, LogicalSnapshot};

pub(super) fn empty_snapshot() -> LogicalSnapshot {
    let mut result = LogicalSnapshot::default();
    for table in ["tasks", "dispatches", "outbox", "service_leases"] {
        result.tables.insert(table.into(), Vec::new());
    }
    result
}

pub(super) fn store_snapshot(
    db: &noko_store_sqlite::SqliteStore,
) -> Result<LogicalSnapshot, String> {
    store_snapshot_at(db, 3)
}

pub(super) fn store_snapshot_at(
    db: &noko_store_sqlite::SqliteStore,
    now: i64,
) -> Result<LogicalSnapshot, String> {
    let raw = snapshot(db)?;
    let mut result = empty_snapshot();
    for item in &raw[0] {
        let v: Value = serde_json::from_str(item).map_err(|e| format!("store: {e}"))?;
        let state = v["state"].as_str().ok_or("store: missing task state")?;
        let mut row = LogicalRow::new();
        row.insert(
            "version".into(),
            CanonValue::Int(
                v["version"]
                    .as_i64()
                    .ok_or("store: missing task version")?
                    .to_string(),
            ),
        );
        row.insert(
            "owner".into(),
            CanonValue::Text(v["owner"].as_str().unwrap_or_default().into()),
        );
        row.insert(
            "active".into(),
            CanonValue::Int(
                if matches!(
                    state,
                    "queued" | "running" | "needs_clarification" | "cancel_requested"
                ) {
                    "1"
                } else {
                    "0"
                }
                .into(),
            ),
        );
        result
            .tables
            .get_mut("tasks")
            .ok_or("missing tasks")?
            .push(row);
    }
    for item in &raw[1] {
        let v: Value = serde_json::from_str(item).map_err(|e| format!("store: {e}"))?;
        let phase = phase_name(v["phase"].as_i64().ok_or("store: missing phase")?)?;
        let status = match v["state"].as_str() {
            Some("prepared") => "prepared",
            Some("running") => "launched",
            Some("completed") => "completed",
            Some("recovery_required") => "uncertain",
            _ => return Err("store: invalid dispatch status".into()),
        };
        let mut row = LogicalRow::new();
        row.insert("phase".into(), CanonValue::Text(phase.into()));
        row.insert("status".into(), CanonValue::Text(status.into()));
        result
            .tables
            .get_mut("dispatches")
            .ok_or("missing dispatches")?
            .push(row);
    }
    for item in &raw[2] {
        let v: Value = serde_json::from_str(item).map_err(|e| format!("store: {e}"))?;
        let seq = v["seq"].as_i64().ok_or("store: missing outbox sequence")?;
        let mut row = LogicalRow::new();
        row.insert(
            "status".into(),
            CanonValue::Text(outbox_projection(db, seq, now)?.to_string()),
        );
        result
            .tables
            .get_mut("outbox")
            .ok_or("missing outbox")?
            .push(row);
    }
    for item in &raw[3] {
        let v: Value = serde_json::from_str(item).map_err(|e| format!("store: {e}"))?;
        let stale = DateTime::parse_from_rfc3339(
            v["stale_after"]
                .as_str()
                .ok_or("store: missing lease deadline")?,
        )
        .map_err(|e| format!("store: {e}"))?
        .timestamp();
        let mut row = LogicalRow::new();
        row.insert(
            "holder".into(),
            v["holder"]
                .as_str()
                .map_or(CanonValue::Null, |s| CanonValue::Text(s.into())),
        );
        row.insert(
            "generation".into(),
            CanonValue::Int(
                v["generation"]
                    .as_i64()
                    .ok_or("store: missing lease generation")?
                    .to_string(),
            ),
        );
        row.insert("stale_after".into(), CanonValue::Int(stale.to_string()));
        result
            .tables
            .get_mut("service_leases")
            .ok_or("missing leases")?
            .push(row);
    }
    result.normalize();
    Ok(result)
}
