//! Durable transport metadata and explicit recovery operations.
use chrono::{DateTime, Utc};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;

use crate::store::{self, SpecialistError, SqliteSpecialistStore};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Recipient {
    pub account_id: String,
    pub actor_id: String,
    pub room_id: String,
    pub thread_id: String,
}

pub fn init_schema_tx(tx: &mut Tx<'_>) -> Result<(), noko_sqlitex::turso::SqlitexError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS specialist_intake_metadata (
        task_id TEXT PRIMARY KEY, account_id TEXT NOT NULL, actor_id TEXT NOT NULL,
        room_id TEXT NOT NULL, thread_id TEXT NOT NULL, route TEXT NOT NULL, source_event_id TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS specialist_tracker_tasks (
        task_id TEXT PRIMARY KEY, remote_task_id TEXT NOT NULL UNIQUE
    );
    CREATE TABLE IF NOT EXISTS specialist_dispatch_reconciliations (
        dispatch_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, expected_version INTEGER NOT NULL,
        outcome TEXT NOT NULL, evidence TEXT NOT NULL
    );")
}

/// Ingest an event idempotently, including its complete principal and routing metadata.
pub fn ingest_principal_request_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    recipient: &Recipient,
    route: &str,
    source_event_id: &str,
    payload: &[u8],
    now: DateTime<Utc>,
) -> Result<bool, SpecialistError> {
    if [
        recipient.account_id.as_str(),
        recipient.actor_id.as_str(),
        recipient.room_id.as_str(),
        route,
        source_event_id,
    ]
    .iter()
    .any(|s| s.is_empty())
    {
        return Err(SpecialistError::InvalidTransition);
    }
    let old: Option<(String,String,String,String,String,String)> = tx.connection().query_row(
        "SELECT account_id,actor_id,room_id,thread_id,route,source_event_id FROM specialist_intake_metadata WHERE task_id=?1",
        params![task_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?)),
    ).optional()?;
    let metadata = (
        recipient.account_id.clone(),
        recipient.actor_id.clone(),
        recipient.room_id.clone(),
        recipient.thread_id.clone(),
        route.to_owned(),
        source_event_id.to_owned(),
    );
    if old.as_ref().is_some_and(|value| value != &metadata) {
        return Err(SpecialistError::Conflict(
            "request differs from prior intake".into(),
        ));
    }
    let principal = crate::status_reply::deterministic_id(&[
        &recipient.account_id,
        &recipient.actor_id,
        &recipient.room_id,
        &recipient.thread_id,
    ]);
    let inserted = store::ingest_request_tx(tx, task_id, &principal, payload, now)?;
    if !inserted && old.is_none() {
        return Err(SpecialistError::Conflict(
            "request lacks prior transport metadata".into(),
        ));
    }
    if inserted {
        tx.connection().execute("INSERT INTO specialist_intake_metadata(task_id,account_id,actor_id,room_id,thread_id,route,source_event_id) VALUES(?1,?2,?3,?4,?5,?6,?7)", params![task_id,recipient.account_id,recipient.actor_id,recipient.room_id,recipient.thread_id,route,source_event_id])?;
        tx.connection().execute("UPDATE specialist_outbox SET account_id=?2,actor_id=?3,room_id=?4,thread_id=?5 WHERE task_id=?1", params![task_id,recipient.account_id,recipient.actor_id,recipient.room_id,recipient.thread_id])?;
    }
    Ok(inserted)
}

pub fn map_tracker_task_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    remote_task_id: &str,
) -> Result<(), SpecialistError> {
    if task_id.is_empty() || remote_task_id.is_empty() {
        return Err(SpecialistError::InvalidTransition);
    }
    let existing: Option<String> = tx
        .connection()
        .query_row(
            "SELECT remote_task_id FROM specialist_tracker_tasks WHERE task_id=?1",
            params![task_id],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(value) = existing {
        return if value == remote_task_id {
            Ok(())
        } else {
            Err(SpecialistError::Conflict(
                "tracker task mapping differs".into(),
            ))
        };
    }
    let occupied: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM specialist_tracker_tasks WHERE remote_task_id=?1)",
        params![remote_task_id],
        |r| r.get::<_, i64>(0).map(|v| v != 0),
    )?;
    if occupied {
        return Err(SpecialistError::Conflict(
            "tracker task mapping differs".into(),
        ));
    }
    tx.connection().execute(
        "INSERT INTO specialist_tracker_tasks(task_id,remote_task_id) VALUES(?1,?2)",
        params![task_id, remote_task_id],
    )?;
    Ok(())
}

pub fn tracker_task_tx(
    tx: &Tx<'_>,
    task_id: &str,
) -> Result<Option<String>, noko_sqlitex::turso::SqlitexError> {
    tx.connection()
        .query_row(
            "SELECT remote_task_id FROM specialist_tracker_tasks WHERE task_id=?1",
            params![task_id],
            |r| r.get(0),
        )
        .optional()
}

pub fn reconcile_dispatch_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    request_id: &str,
    expected_version: i64,
    outcome: &str,
    evidence: &str,
) -> Result<(), SpecialistError> {
    if evidence.trim().is_empty() || !matches!(outcome, "confirmed_no_effect" | "terminal_failure")
    {
        return Err(SpecialistError::InvalidTransition);
    }
    let prior: Option<(String, i64, String, String)> = tx.connection().query_row(
        "SELECT task_id,expected_version,outcome,evidence FROM specialist_dispatch_reconciliations WHERE dispatch_id=?1",
        params![request_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)),
    ).optional()?;
    let evidence: String = evidence.chars().take(2_000).collect();
    if let Some((old_task, old_version, old_outcome, old_evidence)) = prior {
        return if old_task == task_id
            && old_version == expected_version
            && old_outcome == outcome
            && old_evidence == evidence
        {
            Ok(())
        } else {
            Err(SpecialistError::Conflict(
                "dispatch reconciliation differs".into(),
            ))
        };
    }
    let row: Option<(i64,String)> = tx.connection().query_row("SELECT t.version,d.state FROM specialist_tasks t JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.task_id=?1 AND d.dispatch_id=?2", params![task_id,request_id], |r| Ok((r.get(0)?,r.get(1)?))).optional()?;
    let (version, state) = row.ok_or(SpecialistError::NotFound)?;
    if version != expected_version {
        return Err(SpecialistError::TaskVersionConflict);
    }
    if state != "recovery_required" {
        return Err(SpecialistError::InvalidTransition);
    }
    tx.connection().execute("UPDATE specialist_dispatches SET state='completed' WHERE dispatch_id=?1 AND state='recovery_required'",params![request_id])?;
    tx.connection().execute("UPDATE specialist_tasks SET state='failed',version=version+1 WHERE task_id=?1 AND version=?2",params![task_id,expected_version])?;
    tx.connection().execute("INSERT INTO specialist_dispatch_reconciliations(dispatch_id,task_id,expected_version,outcome,evidence) VALUES(?1,?2,?3,?4,?5)",params![request_id,task_id,expected_version,outcome,evidence])?;
    Ok(())
}

impl SqliteSpecialistStore<'_> {
    pub fn ingest_principal_request(
        &self,
        task_id: &str,
        recipient: &Recipient,
        route: &str,
        source_event_id: &str,
        payload: &[u8],
        now: DateTime<Utc>,
    ) -> Result<bool, SpecialistError> {
        self.immediate(|tx| {
            ingest_principal_request_tx(
                tx,
                task_id,
                recipient,
                route,
                source_event_id,
                payload,
                now,
            )
        })
    }
    pub fn map_tracker_task(
        &self,
        task_id: &str,
        remote_task_id: &str,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| map_tracker_task_tx(tx, task_id, remote_task_id))
    }
    pub fn tracker_task(&self, task_id: &str) -> Result<Option<String>, SpecialistError> {
        self.immediate(|tx| Ok(tracker_task_tx(tx, task_id)?))
    }
    pub fn reconcile_dispatch(
        &self,
        task_id: &str,
        request_id: &str,
        expected_version: i64,
        outcome: &str,
        evidence: &str,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| {
            reconcile_dispatch_tx(tx, task_id, request_id, expected_version, outcome, evidence)
        })
    }
}
