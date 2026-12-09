use chrono::{DateTime, Duration, Utc};
use noko_store_sqlite::Tx;
use rusqlite::{OptionalExtension, params};

use crate::router::format_utc_seconds;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxHead {
    pub seq: i64,
    pub task_id: String,
    pub destination: String,
    pub payload: String,
    pub generation: i64,
}

pub fn init_outbox_schema_tx(tx: &mut Tx<'_>) -> rusqlite::Result<()> {
    tx.connection().execute_batch(
        "CREATE TABLE IF NOT EXISTS specialist_outbox (
           seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL,
           destination TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL,
           state TEXT NOT NULL DEFAULT 'pending', generation INTEGER NOT NULL DEFAULT 0,
           next_retry_at TEXT, stale_after TEXT
         );
         CREATE INDEX IF NOT EXISTS specialist_outbox_head
           ON specialist_outbox(task_id, destination, state, created_at, seq);",
    )
}

/// Oldest unfinished row of one ordered stream, returned only when it is due.
const SELECT_OUTBOX_HEAD_SQL: &str =
    "SELECT seq,task_id,destination,payload,generation FROM specialist_outbox
     WHERE seq=(SELECT seq FROM specialist_outbox WHERE task_id=?1 AND destination=?2
                AND state NOT IN ('delivered','permanent_failure') ORDER BY created_at,seq LIMIT 1)
       AND (state='pending' OR (state='retryable_failure' AND next_retry_at<=?3))";

pub fn enqueue_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    destination: &str,
    payload: &str,
    created_at: DateTime<Utc>,
) -> rusqlite::Result<i64> {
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
) -> rusqlite::Result<Option<OutboxHead>> {
    tx.connection()
        .query_row(
            SELECT_OUTBOX_HEAD_SQL,
            params![task_id, destination, format_utc_seconds(now)],
            |r| {
                Ok(OutboxHead {
                    seq: r.get(0)?,
                    task_id: r.get(1)?,
                    destination: r.get(2)?,
                    payload: r.get(3)?,
                    generation: r.get(4)?,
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
) -> rusqlite::Result<Option<i64>> {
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
) -> rusqlite::Result<bool> {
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

pub fn fence_stale_delivering_tx(tx: &mut Tx<'_>, now: DateTime<Utc>) -> rusqlite::Result<usize> {
    tx.connection().execute("UPDATE specialist_outbox SET state='uncertain' WHERE state='delivering' AND stale_after<?1", [format_utc_seconds(now)])
}

pub fn reconcile_uncertain_tx(
    tx: &mut Tx<'_>,
    seq: i64,
    delivered: bool,
) -> rusqlite::Result<bool> {
    let state = if delivered { "delivered" } else { "pending" };
    Ok(tx.connection().execute(
        "UPDATE specialist_outbox SET state=?2 WHERE seq=?1 AND state='uncertain'",
        params![seq, state],
    )? == 1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;

    #[test]
    fn head_selection_uses_the_outbox_head_index() {
        let mut conn = Connection::open_in_memory().unwrap();
        let transaction = conn.transaction().unwrap();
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
