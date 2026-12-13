use chrono::{DateTime, Duration, Utc};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;

use crate::router::format_utc_seconds;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxHead {
    pub seq: i64,
    pub task_id: String,
    pub destination: String,
    pub payload: String,
    pub generation: i64,
    pub event_id: String,
    pub account_id: Option<String>,
    pub actor_id: Option<String>,
    pub room_id: Option<String>,
    pub thread_id: Option<String>,
    pub operation: String,
}

pub fn init_outbox_schema_tx(tx: &mut Tx<'_>) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    let conn = tx.connection();
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_outbox (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL,
        destination TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL,
        state TEXT NOT NULL DEFAULT 'pending', generation INTEGER NOT NULL DEFAULT 0,
        next_retry_at TEXT, stale_after TEXT
    );
    CREATE INDEX IF NOT EXISTS specialist_outbox_head
        ON specialist_outbox(task_id, destination, state, created_at, seq);",
    )?;
    for (column, definition) in [
        ("event_id", "TEXT"),
        ("account_id", "TEXT"),
        ("actor_id", "TEXT"),
        ("room_id", "TEXT"),
        ("thread_id", "TEXT"),
        ("operation", "TEXT NOT NULL DEFAULT 'lifecycle'"),
        ("remote_receipt_id", "TEXT"),
    ] {
        let exists: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('specialist_outbox') WHERE name=?1)",
            params![column],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )?;
        if !exists {
            conn.execute_batch(&format!(
                "ALTER TABLE specialist_outbox ADD COLUMN {column} {definition}"
            ))?;
        }
    }
    conn.execute_batch("UPDATE specialist_outbox SET event_id='outbox-' || seq WHERE event_id IS NULL;
        CREATE UNIQUE INDEX IF NOT EXISTS specialist_outbox_event_id ON specialist_outbox(event_id);
        CREATE TRIGGER IF NOT EXISTS specialist_outbox_assign_event_id AFTER INSERT ON specialist_outbox
        WHEN NEW.event_id IS NULL BEGIN
            UPDATE specialist_outbox SET event_id='outbox-' || NEW.seq WHERE seq=NEW.seq;
        END;")
}

/// Oldest unfinished row of one ordered stream, returned only when it is due.
const SELECT_OUTBOX_HEAD_SQL: &str =
    "SELECT seq,task_id,destination,payload,generation,event_id,account_id,actor_id,room_id,thread_id,operation FROM specialist_outbox
     WHERE seq=(SELECT seq FROM specialist_outbox WHERE task_id=?1 AND destination=?2
                AND state NOT IN ('delivered','permanent_failure') ORDER BY created_at,seq LIMIT 1)
       AND (state='pending' OR (state='retryable_failure' AND next_retry_at<=?3))";

pub fn enqueue_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    destination: &str,
    payload: &str,
    created_at: DateTime<Utc>,
) -> Result<i64, noko_sqlitex::turso::SqlitexError> {
    let conn = tx.connection();
    conn.execute(
        "INSERT INTO specialist_outbox(task_id,destination,payload,created_at) VALUES(?1,?2,?3,?4)",
        params![
            task_id,
            destination,
            payload,
            format_utc_seconds(created_at)
        ],
    )?;
    Ok(conn.last_insert_rowid())
}

pub fn select_outbox_head_tx(
    tx: &Tx<'_>,
    task_id: &str,
    destination: &str,
    now: DateTime<Utc>,
) -> Result<Option<OutboxHead>, noko_sqlitex::turso::SqlitexError> {
    tx.connection()
        .prepare_cached(SELECT_OUTBOX_HEAD_SQL)?
        .query_row(
            params![task_id, destination, format_utc_seconds(now)],
            |r| {
                Ok(OutboxHead {
                    seq: r.get(0)?,
                    task_id: r.get(1)?,
                    destination: r.get(2)?,
                    payload: r.get(3)?,
                    generation: r.get(4)?,
                    event_id: r.get(5)?,
                    account_id: r.get(6)?,
                    actor_id: r.get(7)?,
                    room_id: r.get(8)?,
                    thread_id: r.get(9)?,
                    operation: r.get(10)?,
                })
            },
        )
        .optional()
}

pub fn begin_delivery_tx(
    tx: &mut Tx<'_>,
    head: &OutboxHead,
    now: DateTime<Utc>,
    stale_after: DateTime<Utc>,
) -> Result<Option<i64>, noko_sqlitex::turso::SqlitexError> {
    let selected = select_outbox_head_tx(tx, &head.task_id, &head.destination, now)?;
    if selected.as_ref().map(|h| (h.seq, h.generation)) != Some((head.seq, head.generation)) {
        return Ok(None);
    }
    let changed = tx.connection().execute(
        "UPDATE specialist_outbox SET state='delivering',generation=generation+1,stale_after=?2 WHERE seq=?1 AND generation=?3 AND state IN ('pending','retryable_failure')",
        params![head.seq,format_utc_seconds(stale_after),head.generation],
    )?;
    Ok((changed == 1).then_some(head.generation + 1))
}

pub fn complete_delivery_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    generation: i64,
) -> Result<(), crate::store::SpecialistError> {
    let changed = tx.connection().execute("UPDATE specialist_outbox SET state='delivered' WHERE seq=?1 AND generation=?2 AND state='delivering'", params![seq,generation])?;
    if changed != 1 {
        return Err(crate::store::SpecialistError::DeliveryFence);
    }
    Ok(())
}

pub fn fail_delivery_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    generation: i64,
    now: DateTime<Utc>,
    retry_seconds: Option<i64>,
) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    let (state, retry) = match retry_seconds {
        Some(seconds) => (
            "retryable_failure",
            Some(format_utc_seconds(
                now + Duration::seconds(seconds.clamp(1, 60)),
            )),
        ),
        None => ("permanent_failure", None),
    };
    Ok(tx.connection().execute("UPDATE specialist_outbox SET state=?3,next_retry_at=?4 WHERE seq=?1 AND generation=?2 AND state='delivering'", params![seq,generation,state,retry])? == 1)
}

pub fn fence_stale_delivering_tx(
    tx: &mut Tx<'_>,
    now: DateTime<Utc>,
) -> Result<usize, noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute("UPDATE specialist_outbox SET state='uncertain' WHERE state='delivering' AND stale_after<?1", params![format_utc_seconds(now)])
}

pub fn reconcile_uncertain_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    delivered: bool,
) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    // A missing receipt is not evidence that a remote write had no effect.
    // Keep the event fenced until an explicit reconciliation settles it.
    if !delivered {
        return Ok(false);
    }
    let state = "delivered";
    Ok(tx.connection().execute(
        "UPDATE specialist_outbox SET state=?2 WHERE seq=?1 AND state='uncertain'",
        params![seq, state],
    )? == 1)
}

/// List eligible per-task destination heads in deterministic order.
pub fn list_pending_tx(
    tx: &Tx<'_>,
    now: DateTime<Utc>,
) -> Result<Vec<OutboxHead>, noko_sqlitex::turso::SqlitexError> {
    let mut stmt = tx.connection().prepare(
        "SELECT DISTINCT task_id,destination FROM specialist_outbox
         WHERE state NOT IN ('delivered','permanent_failure') ORDER BY task_id,destination",
    )?;
    let keys: Vec<(String, String)> = stmt
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<Result<_, noko_sqlitex::turso::SqlitexError>>()?;
    let mut heads = Vec::new();
    for (task, destination) in keys {
        if let Some(head) = select_outbox_head_tx(tx, &task, &destination, now)? {
            heads.push(head);
        }
    }
    Ok(heads)
}

pub fn list_uncertain_tx(
    tx: &Tx<'_>,
) -> Result<Vec<OutboxHead>, noko_sqlitex::turso::SqlitexError> {
    let mut stmt = tx.connection().prepare(
        "SELECT seq,task_id,destination,payload,generation,event_id,account_id,actor_id,room_id,thread_id,operation
         FROM specialist_outbox WHERE state='uncertain' ORDER BY seq",
    )?;
    stmt.query_map([], |r| {
        Ok(OutboxHead {
            seq: r.get(0)?,
            task_id: r.get(1)?,
            destination: r.get(2)?,
            payload: r.get(3)?,
            generation: r.get(4)?,
            event_id: r.get(5)?,
            account_id: r.get(6)?,
            actor_id: r.get(7)?,
            room_id: r.get(8)?,
            thread_id: r.get(9)?,
            operation: r.get(10)?,
        })
    })?
    .collect()
}

pub fn mark_uncertain_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    generation: i64,
) -> Result<bool, noko_sqlitex::turso::SqlitexError> {
    Ok(tx.connection().execute(
        "UPDATE specialist_outbox SET state='uncertain' WHERE seq=?1 AND generation=?2 AND state='delivering'",
        params![seq, generation],
    )? == 1)
}

pub fn complete_delivery_with_receipt_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    generation: i64,
    receipt: &str,
) -> Result<(), crate::store::SpecialistError> {
    if receipt.is_empty() {
        return Err(crate::store::SpecialistError::InvalidTransition);
    }
    let changed = tx.connection().execute(
        "UPDATE specialist_outbox SET state='delivered',remote_receipt_id=?3 WHERE seq=?1 AND generation=?2 AND state='delivering'",
        params![seq, generation, receipt],
    )?;
    if changed != 1 {
        return Err(crate::store::SpecialistError::DeliveryFence);
    }
    Ok(())
}

pub fn reconcile_delivery_tx(
    tx: &mut Tx<'_>,
    event_id: &str,
    expected_generation: i64,
    receipt: &str,
) -> Result<(), crate::store::SpecialistError> {
    if receipt.is_empty() {
        return Err(crate::store::SpecialistError::InvalidTransition);
    }
    let changed = tx.connection().execute(
        "UPDATE specialist_outbox SET state='delivered',remote_receipt_id=?3 WHERE event_id=?1 AND generation=?2 AND state='uncertain'",
        params![event_id, expected_generation, receipt],
    )?;
    if changed != 1 {
        return Err(crate::store::SpecialistError::DeliveryFence);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn head_selection_uses_the_outbox_head_index() {
        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let mut db = noko_store_sqlite::schema::open(&root.path().canonicalize().unwrap()).unwrap();
        let transaction = db.connection_mut().transaction().unwrap();
        let mut tx = Tx::new(&transaction);
        init_outbox_schema_tx(&mut tx).unwrap();
        // Initialization runs on every open and must stay repeatable.
        init_outbox_schema_tx(&mut tx).unwrap();
        let mut statement = tx
            .connection()
            .prepare(&format!("EXPLAIN QUERY PLAN {SELECT_OUTBOX_HEAD_SQL}"))
            .unwrap();
        let plan = statement
            .query_map(params!["task", "destination", "now"], |row| {
                row.get::<_, String>(3)
            })
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        assert!(
            plan.iter()
                .any(|step| step.contains("INDEX specialist_outbox_head")),
            "{plan:?}"
        );
        assert!(
            !plan
                .iter()
                .any(|step| step.contains("SCAN specialist_outbox")),
            "{plan:?}"
        );
    }
}
