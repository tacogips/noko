//! Caller-transaction-scoped durable routine records.
use noko_clock::InstantUtc;
use noko_routine::{
    RoutineFilter, RoutineRecord, RoutineStatus, record_run_completion, resolve_overlap,
};
use noko_session::store::StoreError;
use noko_sqlitex::turso::{OptionalExtension, params};

use crate::error::backend;
use crate::{SqliteStore, tx::Tx};

pub(crate) const SCHEMA: &str = r"
CREATE TABLE IF NOT EXISTS routines (
    id TEXT PRIMARY KEY NOT NULL,
    record TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS routines_status_id ON routines (json_extract(record, '$.status'), id);
CREATE INDEX IF NOT EXISTS routines_workflow_id ON routines (json_extract(record, '$.workflow'), id);
";

fn validate(record: &RoutineRecord) -> Result<(), StoreError> {
    if record.id.trim().is_empty() {
        return Err(backend("routine id is required"));
    }
    if let Some(settings) = &record.overlap {
        // Validate limits even when no policy is specified.
        let mut settings = settings.clone();
        if settings.policy.is_none() {
            settings.policy = Some("skip".into());
        }
        resolve_overlap(Some(&settings), None).map_err(backend)?;
    }
    Ok(())
}

fn decode(id: &str, json: &str) -> Result<RoutineRecord, StoreError> {
    let record: RoutineRecord = serde_json::from_str(json).map_err(backend)?;
    if record.id != id {
        return Err(backend("routine record id mismatch"));
    }
    validate(&record)?;
    Ok(record)
}

/// Load a routine, rejecting malformed or mismatched stored records.
pub fn get(tx: &Tx<'_>, id: &str) -> Result<Option<RoutineRecord>, StoreError> {
    let json: Option<String> = tx
        .connection()
        .query_row(
            "SELECT record FROM routines WHERE id = ?1",
            params![id],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?;
    json.map(|json| decode(id, &json)).transpose()
}

/// List routines in stable identifier order, optionally filtered and bounded.
pub fn list(tx: &Tx<'_>, filter: &RoutineFilter) -> Result<Vec<RoutineRecord>, StoreError> {
    list_owned(tx, filter, None)
}

/// List routines with an optional persisted-owner filter applied before the limit.
pub fn list_owned(
    tx: &Tx<'_>,
    filter: &RoutineFilter,
    owner: Option<&str>,
) -> Result<Vec<RoutineRecord>, StoreError> {
    filter.validate().map_err(backend)?;
    let status = filter.status.map(|status| match status {
        RoutineStatus::Active => "active",
        RoutineStatus::Disabled => "disabled",
        RoutineStatus::Completed => "completed",
    });
    let workflow = filter.workflow.as_deref();
    let predicate = match (status, workflow) {
        (Some(_), Some(_)) => {
            " WHERE json_extract(record, '$.status') = ?1 AND json_extract(record, '$.workflow') = ?2"
        }
        (Some(_), None) => " WHERE json_extract(record, '$.status') = ?1",
        (None, Some(_)) => " WHERE json_extract(record, '$.workflow') = ?2",
        (None, None) => "",
    };
    let sql = format!(
        "SELECT id, record FROM routines{predicate}{} ORDER BY id LIMIT ?3",
        if predicate.is_empty() {
            " WHERE (?4 IS NULL OR json_extract(record, '$.owner') = ?4)"
        } else {
            " AND (?4 IS NULL OR json_extract(record, '$.owner') = ?4)"
        }
    );
    let mut statement = tx.connection().prepare(&sql).map_err(backend)?;
    let rows = statement
        .query_map(
            params![status, workflow, filter.limit.map_or(-1, i64::from), owner],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
        )
        .map_err(backend)?;
    rows.map(|row| {
        let (id, json) = row.map_err(backend)?;
        decode(&id, &json)
    })
    .collect()
}

/// A record and its optional immutable origin from the same SQLite snapshot.
pub type RoutineWithOrigin = (RoutineRecord, Option<serde_json::Value>);

fn decode_with_origin(id: &str, json: &str) -> Result<RoutineWithOrigin, StoreError> {
    let record = decode(id, json)?;
    let value: serde_json::Value = serde_json::from_str(json).map_err(backend)?;
    let origin = value.get("origin").cloned();
    if let Some(origin) = &origin
        && (!origin.is_object() || serde_json::to_vec(origin).map_err(backend)?.len() > 65_536)
    {
        return Err(backend("invalid routine origin"));
    }
    Ok((record, origin))
}

/// Read one record with origin, refusing records larger than the byte budget before allocation.
pub fn get_with_origin_bounded(
    tx: &Tx<'_>,
    id: &str,
    max_bytes: usize,
) -> Result<Option<RoutineWithOrigin>, StoreError> {
    let limit = i64::try_from(max_bytes).map_err(backend)?;
    let row: Option<Option<String>> = tx.connection().query_row(
        "SELECT CASE WHEN length(CAST(record AS BLOB)) <= ?2 THEN record ELSE NULL END FROM routines WHERE id = ?1",
        params![id, limit], |row| row.get(0)).optional().map_err(backend)?;
    match row {
        None => Ok(None),
        Some(None) => Err(backend("routine byte limit exceeded")),
        Some(Some(json)) => decode_with_origin(id, &json).map(Some),
    }
}

/// List records and origins under one snapshot and aggregate encoded-byte budget.
pub fn list_with_origin_bounded(
    tx: &Tx<'_>,
    filter: &RoutineFilter,
    max_bytes: usize,
) -> Result<Vec<RoutineWithOrigin>, StoreError> {
    filter.validate().map_err(backend)?;
    let status = filter.status.map(|s| match s {
        RoutineStatus::Active => "active",
        RoutineStatus::Disabled => "disabled",
        RoutineStatus::Completed => "completed",
    });
    let workflow = filter.workflow.as_deref();
    let predicate = match (status, workflow) {
        (Some(_), Some(_)) => {
            " WHERE json_extract(record, '$.status') = ?1 AND json_extract(record, '$.workflow') = ?2"
        }
        (Some(_), None) => " WHERE json_extract(record, '$.status') = ?1",
        (None, Some(_)) => " WHERE json_extract(record, '$.workflow') = ?2",
        (None, None) => "",
    };
    let sql = format!(
        "SELECT id, CASE WHEN length(CAST(record AS BLOB)) <= ?4 THEN record ELSE NULL END FROM routines{predicate} ORDER BY id LIMIT ?3"
    );
    let mut statement = tx.connection().prepare(&sql).map_err(backend)?;
    let limit = i64::try_from(max_bytes).map_err(backend)?;
    let mut rows = statement
        .query(params![
            status,
            workflow,
            filter.limit.map_or(-1, i64::from),
            limit
        ])
        .map_err(backend)?;
    let mut result = Vec::new();
    let mut remaining = max_bytes;
    while let Some(row) = rows.next().map_err(backend)? {
        let id: String = row.get(0).map_err(backend)?;
        let json: Option<String> = row.get(1).map_err(backend)?;
        let json = json.ok_or_else(|| backend("routine byte limit exceeded"))?;
        remaining = remaining
            .checked_sub(json.len())
            .ok_or_else(|| backend("routine byte limit exceeded"))?;
        result.push(decode_with_origin(&id, &json)?);
    }
    Ok(result)
}

/// Insert a new record; existing identifiers are refused.
pub fn create(tx: &Tx<'_>, record: &RoutineRecord) -> Result<(), StoreError> {
    validate(record)?;
    let json = serde_json::to_string(record).map_err(backend)?;
    tx.connection()
        .execute(
            "INSERT INTO routines (id, record) VALUES (?1, ?2)",
            params![record.id, json],
        )
        .map_err(backend)?;
    Ok(())
}

/// Insert a routine and its immutable authenticated owner atomically.
pub fn create_with_owner(
    tx: &Tx<'_>,
    record: &RoutineRecord,
    owner: &str,
) -> Result<(), StoreError> {
    validate(record)?;
    if owner.trim().is_empty() {
        return Err(backend("routine owner is required"));
    }
    let mut value = serde_json::to_value(record).map_err(backend)?;
    value
        .as_object_mut()
        .ok_or_else(|| backend("invalid routine"))?
        .insert("owner".into(), owner.into());
    let json = serde_json::to_string(&value).map_err(backend)?;
    tx.connection()
        .execute(
            "INSERT INTO routines (id, record) VALUES (?1, ?2)",
            params![record.id, json],
        )
        .map_err(backend)?;
    Ok(())
}

/// Read the immutable owner attached by the host at creation.
pub fn owner(tx: &Tx<'_>, id: &str) -> Result<Option<String>, StoreError> {
    tx.connection()
        .query_row(
            "SELECT json_extract(record, '$.owner') FROM routines WHERE id = ?1",
            params![id],
            |row| row.get::<_, Option<String>>(0),
        )
        .optional()
        .map(|value| value.flatten())
        .map_err(backend)
}

/// Insert a routine with bounded, host-validated origin metadata.
pub fn create_with_origin(
    tx: &Tx<'_>,
    record: &RoutineRecord,
    origin: Option<&serde_json::Value>,
) -> Result<(), StoreError> {
    validate(record)?;
    let mut value = serde_json::to_value(record).map_err(backend)?;
    if let Some(origin) = origin {
        if !origin.is_object() || serde_json::to_vec(origin).map_err(backend)?.len() > 65_536 {
            return Err(backend("invalid routine origin"));
        }
        value
            .as_object_mut()
            .ok_or_else(|| backend("invalid routine"))?
            .insert("origin".into(), origin.clone());
    }
    let json = serde_json::to_string(&value).map_err(backend)?;
    tx.connection()
        .execute(
            "INSERT INTO routines (id, record) VALUES (?1, ?2)",
            params![record.id, json],
        )
        .map_err(backend)?;
    Ok(())
}

/// Read optional origin metadata from the same record as the routine.
pub fn origin(tx: &Tx<'_>, id: &str) -> Result<Option<serde_json::Value>, StoreError> {
    let json: Option<String> = tx
        .connection()
        .query_row(
            "SELECT record FROM routines WHERE id = ?1",
            params![id],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?;
    let Some(json) = json else {
        return Ok(None);
    };
    let value: serde_json::Value = serde_json::from_str(&json).map_err(backend)?;
    let Some(origin) = value.get("origin") else {
        return Ok(None);
    };
    if !origin.is_object() || serde_json::to_vec(origin).map_err(backend)?.len() > 65_536 {
        return Err(backend("invalid routine origin"));
    }
    Ok(Some(origin.clone()))
}

/// Replace an existing record, returning whether it existed.
pub fn update(tx: &Tx<'_>, record: &RoutineRecord) -> Result<bool, StoreError> {
    validate(record)?;
    let json = serde_json::to_string(record).map_err(backend)?;
    tx.connection()
        .execute(
            "UPDATE routines SET record = CASE WHEN json_type(record, '$.owner') IS NOT NULL
                THEN json_set(CASE WHEN json_type(record, '$.origin') IS NOT NULL
                    THEN json_set(?2, '$.origin', json_extract(record, '$.origin')) ELSE ?2 END,
                    '$.owner', json_extract(record, '$.owner'))
                ELSE CASE WHEN json_type(record, '$.origin') IS NOT NULL
                    THEN json_set(?2, '$.origin', json_extract(record, '$.origin')) ELSE ?2 END END
             WHERE id = ?1",
            params![record.id, json],
        )
        .map(|count| count != 0)
        .map_err(backend)
}

/// Delete a routine, returning whether it existed.
pub fn delete(tx: &Tx<'_>, id: &str) -> Result<bool, StoreError> {
    tx.connection()
        .execute("DELETE FROM routines WHERE id = ?1", params![id])
        .map(|count| count != 0)
        .map_err(backend)
}

impl SqliteStore {
    /// Atomically account for a finished routine run, returning absence for a deleted routine.
    ///
    /// Event hosts call this after a run finishes. It does not change the management
    /// status or event files. Call once per finished run.
    pub fn record_routine_run_completion(
        &self,
        id: &str,
        at: InstantUtc,
    ) -> Result<Option<RoutineRecord>, StoreError> {
        self.immediate_transaction(|tx| {
            let Some(mut record) = get(tx, id)? else {
                return Ok(None);
            };
            record_run_completion(&mut record, at);
            record.updated_at = record.updated_at.max(at);
            if !update(tx, &record)? {
                return Err(backend("routine disappeared while recording completion"));
            }
            Ok(Some(record))
        })
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use chrono::{TimeZone, Utc};
    use std::os::unix::fs::PermissionsExt;

    fn record(id: &str) -> RoutineRecord {
        let now = Utc.timestamp_opt(1_700_000_000, 0).single().unwrap();
        RoutineRecord {
            id: id.into(),
            name: "Example".into(),
            task: "Task".into(),
            schedule: "0 * * * *".into(),
            workflow: "example".into(),
            bot_id: None,
            remote: None,
            completion_criteria: None,
            timezone: None,
            deactivate_workflow_on_completion: false,
            overlap: None,
            instruction: None,
            status: RoutineStatus::Active,
            completed_at: None,
            completion_note: None,
            last_run_at: None,
            run_count: 0,
            created_at: now,
            updated_at: now,
        }
    }

    #[test]
    fn update_preserves_owner_and_legacy_owner_is_absent() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = SqliteStore::from_database(
            crate::schema::open(&root.path().canonicalize().unwrap()).unwrap(),
        );
        let mut owned = record("owned");
        store
            .immediate_transaction(|tx| {
                create_with_owner(tx, &owned, "alice")?;
                create(tx, &record("legacy"))?;
                Ok(())
            })
            .unwrap();
        owned.status = RoutineStatus::Completed;
        store
            .immediate_transaction(|tx| update(tx, &owned))
            .unwrap();
        assert_eq!(
            store
                .transaction(|tx| owner(tx, "owned"))
                .unwrap()
                .as_deref(),
            Some("alice")
        );
        assert_eq!(store.transaction(|tx| owner(tx, "legacy")).unwrap(), None);
        assert_eq!(
            store.transaction(|tx| get(tx, "owned")).unwrap(),
            Some(owned)
        );
    }

    #[test]
    fn update_preserves_origin_with_nested_null() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store = SqliteStore::from_database(
            crate::schema::open(&root.path().canonicalize().unwrap()).unwrap(),
        );
        let origin_value = serde_json::json!({"nested": {"null": null}});
        let mut value = record("origin");
        store
            .immediate_transaction(|tx| create_with_origin(tx, &value, Some(&origin_value)))
            .unwrap();
        value.status = RoutineStatus::Disabled;
        store
            .immediate_transaction(|tx| update(tx, &value))
            .unwrap();
        assert_eq!(
            store.transaction(|tx| origin(tx, "origin")).unwrap(),
            Some(origin_value)
        );
    }
}
