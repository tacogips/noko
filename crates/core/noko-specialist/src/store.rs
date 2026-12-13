use chrono::{DateTime, Utc};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_store_sqlite::Tx;
use ring::digest::SHA256;
use thiserror::Error;

use crate::{delivery, dispatch, lease, monitor, router::format_utc_seconds, status_reply};

#[derive(Debug, Error)]
pub enum SpecialistError {
    #[error("task version conflict")]
    TaskVersionConflict,
    #[error("owner capacity exceeded")]
    CapacityExceeded,
    #[error("invalid transition")]
    InvalidTransition,
    #[error("delivery fence rejected")]
    DeliveryFence,
    #[error("conflict: {0}")]
    Conflict(String),
    #[error("not found")]
    NotFound,
    #[error("invalid launch phase")]
    InvalidLaunchPhase,
    #[error("store error: {0}")]
    Store(String),
}

impl From<noko_sqlitex::turso::SqlitexError> for SpecialistError {
    fn from(value: noko_sqlitex::turso::SqlitexError) -> Self {
        Self::Store(value.to_string())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskState {
    Queued,
    Running,
    NeedsClarification,
    CancelRequested,
    Completed,
    Failed,
    Cancelled,
}
impl TaskState {
    fn as_str(self) -> &'static str {
        match self {
            Self::Queued => "queued",
            Self::Running => "running",
            Self::NeedsClarification => "needs_clarification",
            Self::CancelRequested => "cancel_requested",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }
}

pub fn init_schema_tx(tx: &mut Tx<'_>) -> Result<(), SpecialistError> {
    tx.connection().execute_batch("CREATE TABLE IF NOT EXISTS specialist_tasks (
        task_id TEXT PRIMARY KEY, principal TEXT NOT NULL, request_hash BLOB NOT NULL,
        owner TEXT, state TEXT NOT NULL, version INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL,
        capacity_wait INTEGER NOT NULL DEFAULT 0, event_at TEXT NOT NULL
    );")?;
    dispatch::init_dispatch_schema_tx(tx)?;
    delivery::init_outbox_schema_tx(tx)?;
    tx.connection().execute_batch("DROP TRIGGER IF EXISTS specialist_task_insert_event;
        DROP TRIGGER IF EXISTS specialist_task_update_event;
        CREATE TRIGGER specialist_task_insert_event
        AFTER INSERT ON specialist_tasks BEGIN
        INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation)
        VALUES(NEW.task_id,NEW.principal,json_object('state',NEW.state,'version',NEW.version,'owner',NEW.owner),NEW.event_at,NEW.state);
        END;
        CREATE TRIGGER specialist_task_update_event
        AFTER UPDATE OF version ON specialist_tasks BEGIN
        INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation)
        VALUES(NEW.task_id,NEW.principal,json_object('state',NEW.state,'version',NEW.version,'owner',NEW.owner),NEW.event_at,CASE WHEN OLD.owner IS NOT NEW.owner THEN 'ownership' ELSE NEW.state END);
        END;")?;
    lease::init_lease_schema_tx(tx)?;
    monitor::init_monitor_schema_tx(tx)?;
    status_reply::init_status_schema_tx(tx)?;
    crate::transport_store::init_schema_tx(tx)?;
    tx.connection().execute_batch("DROP TRIGGER IF EXISTS specialist_task_tracker_event;
        CREATE TRIGGER specialist_task_tracker_event AFTER UPDATE OF version ON specialist_tasks
        WHEN NEW.owner IS NOT NULL AND EXISTS(SELECT 1 FROM specialist_intake_metadata WHERE task_id=NEW.task_id)
        BEGIN
        INSERT INTO specialist_outbox(task_id,destination,payload,created_at,operation)
        VALUES(NEW.task_id,'tracker',json_object('state',NEW.state,'version',NEW.version,'owner',NEW.owner),NEW.event_at,CASE WHEN OLD.owner IS NOT NEW.owner THEN 'ownership' ELSE NEW.state END);
        END;")?;
    tx.connection().execute_batch("CREATE TRIGGER IF NOT EXISTS specialist_outbox_recipient
        AFTER INSERT ON specialist_outbox BEGIN
        UPDATE specialist_outbox SET
            account_id=(SELECT account_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id),
            actor_id=(SELECT actor_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id),
            room_id=(SELECT room_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id),
            thread_id=(SELECT thread_id FROM specialist_intake_metadata WHERE task_id=NEW.task_id)
        WHERE seq=NEW.seq AND EXISTS(SELECT 1 FROM specialist_intake_metadata WHERE task_id=NEW.task_id);
        END;")?;
    Ok(())
}

pub fn ingest_request_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    principal: &str,
    canonical_payload: &[u8],
    now: DateTime<Utc>,
) -> Result<bool, SpecialistError> {
    let mut context = ring::digest::Context::new(&SHA256);
    for part in [principal.as_bytes(), canonical_payload] {
        context.update(&(part.len() as u64).to_be_bytes());
        context.update(part);
    }
    let hash = context.finish();
    let conn = tx.connection();
    let existing: Option<Vec<u8>> = conn
        .query_row(
            "SELECT request_hash FROM specialist_tasks WHERE task_id=?1",
            params![task_id],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(existing) = existing {
        return if existing == hash.as_ref() {
            Ok(false)
        } else {
            Err(SpecialistError::Conflict(
                "request differs from prior intake".into(),
            ))
        };
    }
    conn.execute("INSERT INTO specialist_tasks(task_id,principal,request_hash,state,created_at,event_at) VALUES(?1,?2,?3,'queued',?4,?4)", params![task_id,principal,hash.as_ref(),format_utc_seconds(now)])?;
    Ok(true)
}

pub fn claim_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    expected_version: i64,
    owner: &str,
    capacity: i64,
    now: DateTime<Utc>,
) -> Result<(), SpecialistError> {
    let conn = tx.connection();
    let row: Option<(i64, Option<String>, String)> = conn
        .query_row(
            "SELECT version,owner,state FROM specialist_tasks WHERE task_id=?1",
            params![task_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    let (version, current_owner, state) = row.ok_or(SpecialistError::NotFound)?;
    if version != expected_version {
        return Err(SpecialistError::TaskVersionConflict);
    }
    if current_owner.is_some() || state != "queued" {
        return Err(SpecialistError::InvalidTransition);
    }
    let count: i64 = conn.query_row("SELECT count(*) FROM specialist_tasks WHERE owner=?1 AND state IN ('queued','running','needs_clarification','cancel_requested')", params![owner], |r| r.get(0))?;
    if count >= capacity {
        return Err(SpecialistError::CapacityExceeded);
    }
    conn.execute(
        "UPDATE specialist_tasks SET owner=?2,version=version+1,event_at=?4 WHERE task_id=?1 AND version=?3",
        params![task_id, owner, expected_version, format_utc_seconds(now)],
    )?;
    Ok(())
}

pub fn transition_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    expected_version: i64,
    from: TaskState,
    to: TaskState,
    now: DateTime<Utc>,
) -> Result<(), SpecialistError> {
    let conn = tx.connection();
    let row: Option<(i64, String)> = conn
        .query_row(
            "SELECT version,state FROM specialist_tasks WHERE task_id=?1",
            params![task_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    let (version, state) = row.ok_or(SpecialistError::NotFound)?;
    if version != expected_version {
        return Err(SpecialistError::TaskVersionConflict);
    }
    let valid = matches!(
        (from, to),
        (
            TaskState::Queued,
            TaskState::Running
                | TaskState::NeedsClarification
                | TaskState::CancelRequested
                | TaskState::Failed
                | TaskState::Cancelled
        ) | (
            TaskState::Running,
            TaskState::NeedsClarification
                | TaskState::CancelRequested
                | TaskState::Completed
                | TaskState::Failed
                | TaskState::Cancelled
        ) | (
            TaskState::NeedsClarification,
            TaskState::Queued
                | TaskState::Running
                | TaskState::CancelRequested
                | TaskState::Failed
                | TaskState::Cancelled
        ) | (
            TaskState::CancelRequested,
            TaskState::Cancelled | TaskState::Failed
        )
    );
    if state != from.as_str() || !valid {
        return Err(SpecialistError::InvalidTransition);
    }
    conn.execute(
        "UPDATE specialist_tasks SET state=?2,version=version+1,event_at=?4 WHERE task_id=?1 AND version=?3",
        params![task_id, to.as_str(), expected_version, format_utc_seconds(now)],
    )?;
    Ok(())
}

/// Specialist operations sharing the caller's runtime database.
pub struct SqliteSpecialistStore<'a> {
    db: &'a noko_store_sqlite::SqliteStore,
}

impl<'a> SqliteSpecialistStore<'a> {
    #[must_use]
    pub fn new(db: &'a noko_store_sqlite::SqliteStore) -> Self {
        Self { db }
    }

    /// Execute a specialist operation with a caller-owned immediate transaction.
    pub fn immediate<T>(
        &self,
        operation: impl FnOnce(&mut Tx<'_>) -> Result<T, SpecialistError>,
    ) -> Result<T, SpecialistError> {
        let mut domain_error = None;
        let result = self.db.immediate_transaction(|tx| match operation(tx) {
            Ok(value) => Ok(value),
            Err(error) => {
                domain_error = Some(error);
                Err(noko_session::StoreError::Backend(
                    "specialist transaction failed".into(),
                ))
            }
        });
        match result {
            Ok(value) => Ok(value),
            Err(error) => {
                Err(domain_error.unwrap_or_else(|| SpecialistError::Store(error.to_string())))
            }
        }
    }

    pub fn init_schema(&self) -> Result<(), SpecialistError> {
        self.immediate(init_schema_tx)
    }
    pub fn ingest_request(
        &self,
        task_id: &str,
        principal: &str,
        payload: &[u8],
        now: DateTime<Utc>,
    ) -> Result<bool, SpecialistError> {
        self.immediate(|tx| ingest_request_tx(tx, task_id, principal, payload, now))
    }
    pub fn claim(
        &self,
        task_id: &str,
        version: i64,
        owner: &str,
        capacity: i64,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| claim_tx(tx, task_id, version, owner, capacity, now))
    }
    pub fn transition(
        &self,
        task_id: &str,
        version: i64,
        from: TaskState,
        to: TaskState,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| transition_tx(tx, task_id, version, from, to, now))
    }
}

pub fn mark_capacity_wait_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    expected_version: i64,
    now: DateTime<Utc>,
) -> Result<(), SpecialistError> {
    set_capacity_wait_tx(tx, task_id, expected_version, false, now)
}

pub fn reopen_capacity_wait_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    expected_version: i64,
    now: DateTime<Utc>,
) -> Result<(), SpecialistError> {
    set_capacity_wait_tx(tx, task_id, expected_version, true, now)
}

fn set_capacity_wait_tx(
    tx: &mut Tx<'_>,
    task_id: &str,
    expected_version: i64,
    reopen: bool,
    now: DateTime<Utc>,
) -> Result<(), SpecialistError> {
    let conn = tx.connection();
    let row: Option<(i64, String, bool)> = conn
        .query_row(
            "SELECT version,state,capacity_wait FROM specialist_tasks WHERE task_id=?1",
            params![task_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get::<_, i64>(2).map(|v| v != 0)?)),
        )
        .optional()?;
    let (version, state, waiting) = row.ok_or(SpecialistError::NotFound)?;
    if version != expected_version {
        return Err(SpecialistError::TaskVersionConflict);
    }
    if state != "queued" || waiting != reopen {
        return Err(SpecialistError::InvalidTransition);
    }
    conn.execute("UPDATE specialist_tasks SET capacity_wait=?2,version=version+1,event_at=?4 WHERE task_id=?1 AND version=?3",
        params![task_id,!reopen,expected_version,format_utc_seconds(now)])?;
    Ok(())
}

impl SqliteSpecialistStore<'_> {
    pub fn reserve_dispatch(
        &self,
        id: &str,
        task: &str,
        child: &noko_session::SessionSnapshot,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| dispatch::reserve_dispatch_tx(tx, id, task, child))
    }
    pub fn advance_launch_phase(
        &self,
        id: &str,
        phase: dispatch::LaunchPhase,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| dispatch::advance_launch_phase_tx(tx, id, phase))
    }
    pub fn reopen_unstarted(&self, id: &str) -> Result<(), SpecialistError> {
        self.immediate(|tx| dispatch::reopen_unstarted_tx(tx, id))
    }
    pub fn reopen_capacity_wait(
        &self,
        id: &str,
        version: i64,
        now: DateTime<Utc>,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| reopen_capacity_wait_tx(tx, id, version, now))
    }
    pub fn select_outbox_head(
        &self,
        task: &str,
        destination: &str,
        now: DateTime<Utc>,
    ) -> Result<Option<delivery::OutboxHead>, SpecialistError> {
        self.immediate(|tx| Ok(delivery::select_outbox_head_tx(tx, task, destination, now)?))
    }
    pub fn begin_delivery(
        &self,
        head: &delivery::OutboxHead,
        now: DateTime<Utc>,
        stale_after: DateTime<Utc>,
    ) -> Result<Option<i64>, SpecialistError> {
        self.immediate(|tx| Ok(delivery::begin_delivery_tx(tx, head, now, stale_after)?))
    }
    pub fn complete_delivery(&self, seq: i64, generation: i64) -> Result<(), SpecialistError> {
        self.immediate(|tx| delivery::complete_delivery_tx(tx, seq, generation))
    }
    pub fn fail_delivery(
        &self,
        seq: i64,
        generation: i64,
        now: DateTime<Utc>,
        retry_seconds: Option<i64>,
    ) -> Result<bool, SpecialistError> {
        self.immediate(|tx| {
            Ok(delivery::fail_delivery_tx(
                tx,
                seq,
                generation,
                now,
                retry_seconds,
            )?)
        })
    }
    pub fn fence_stale_delivering(&self, now: DateTime<Utc>) -> Result<usize, SpecialistError> {
        self.immediate(|tx| Ok(delivery::fence_stale_delivering_tx(tx, now)?))
    }
    pub fn reconcile_uncertain(&self, seq: i64, delivered: bool) -> Result<bool, SpecialistError> {
        self.immediate(|tx| Ok(delivery::reconcile_uncertain_tx(tx, seq, delivered)?))
    }
    pub fn acquire_lease(
        &self,
        name: &str,
        holder: &str,
        now: DateTime<Utc>,
        stale_after: DateTime<Utc>,
    ) -> Result<Option<lease::ServiceLease>, SpecialistError> {
        self.immediate(|tx| Ok(lease::acquire_lease_tx(tx, name, holder, now, stale_after)?))
    }
    pub fn renew_lease(
        &self,
        name: &str,
        holder: &str,
        generation: i64,
        stale_after: DateTime<Utc>,
    ) -> Result<bool, SpecialistError> {
        self.immediate(|tx| {
            Ok(lease::renew_lease_tx(
                tx,
                name,
                holder,
                generation,
                stale_after,
            )?)
        })
    }
    pub fn release_lease(
        &self,
        name: &str,
        holder: &str,
        generation: i64,
    ) -> Result<bool, SpecialistError> {
        self.immediate(|tx| Ok(lease::release_lease_tx(tx, name, holder, generation)?))
    }
}

impl SqliteSpecialistStore<'_> {
    pub fn list_pending(
        &self,
        now: DateTime<Utc>,
    ) -> Result<Vec<delivery::OutboxHead>, SpecialistError> {
        self.immediate(|tx| Ok(delivery::list_pending_tx(tx, now)?))
    }
    pub fn list_uncertain(&self) -> Result<Vec<delivery::OutboxHead>, SpecialistError> {
        self.immediate(|tx| Ok(delivery::list_uncertain_tx(tx)?))
    }
    pub fn mark_uncertain(&self, seq: i64, generation: i64) -> Result<bool, SpecialistError> {
        self.immediate(|tx| Ok(delivery::mark_uncertain_tx(tx, seq, generation)?))
    }
    pub fn complete_delivery_with_receipt(
        &self,
        seq: i64,
        generation: i64,
        receipt: &str,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| {
            delivery::complete_delivery_with_receipt_tx(tx, seq, generation, receipt)
        })
    }
    pub fn reconcile_delivery(
        &self,
        event_id: &str,
        generation: i64,
        receipt: &str,
    ) -> Result<(), SpecialistError> {
        self.immediate(|tx| delivery::reconcile_delivery_tx(tx, event_id, generation, receipt))
    }
}
