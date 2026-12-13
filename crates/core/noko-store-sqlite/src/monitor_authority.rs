//! Durable, fenced authority for a target session's monitor.
use crate::SqliteStore;
use crate::error::backend;
use noko_session::{model::SessionId, store::StoreError};
use noko_sqlitex::turso::{OptionalExtension, params};

/// Counters and fencing epoch assigned to a monitor attachment.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MonitorAuthority {
    pub epoch: i64,
    pub intervention_count: i64,
    pub restart_count: i64,
}

impl SqliteStore {
    /// Record confirmed teardown while the monitor and the execution instance are fenced.
    pub fn record_monitor_drain(&self, id: &SessionId, epoch: i64) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            let header: String = tx.connection().query_row(
                "SELECT s.header_json FROM workflow_runtime_snapshots s JOIN workflow_monitor_authority a ON a.session_id=s.session_id WHERE s.session_id=?1 AND a.epoch=?2 AND a.active=1 AND NOT EXISTS(SELECT 1 FROM workflow_session_claims c WHERE c.session_id=s.session_id AND c.phase!='released') AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs p WHERE p.session_id=s.session_id AND p.settled=0)",
                params![id.as_str(), epoch], |row| row.get(0),
            ).map_err(backend)?;
            let snapshot: noko_session::SessionSnapshot = serde_json::from_str(&header).map_err(backend)?;
            if !snapshot.status.is_terminal() { return Err(StoreError::InvocationConflict); }
            tx.connection().execute(
                "INSERT INTO workflow_monitor_drains(session_id,epoch,snapshot_header) VALUES(?1,?2,?3) ON CONFLICT(session_id) DO UPDATE SET epoch=excluded.epoch,snapshot_header=excluded.snapshot_header",
                params![id.as_str(), epoch, header],
            ).map_err(backend)?;
            Ok(())
        })
    }
    /// Record that a session was admitted by the serve execution surface.
    pub fn record_serve_admission(&self, id: &SessionId) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "INSERT OR IGNORE INTO workflow_serve_admissions(session_id) VALUES(?1)",
                    params![id.as_str()],
                )
                .map(|_| ())
                .map_err(backend)
        })
    }

    /// Check whether a session was admitted by serve.
    pub fn is_serve_admitted(&self, id: &SessionId) -> Result<bool, StoreError> {
        self.transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_serve_admissions WHERE session_id=?1)",
                    params![id.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(backend)
        })
    }

    /// Clear abandoned attachments only while holding the exclusive store monitor owner lock.
    /// The next acquisition advances the epoch, fencing all former owners.
    pub fn recover_monitor_authorities(&self) -> Result<usize, StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection()
                .execute(
                    "UPDATE workflow_monitor_authority SET active=0 WHERE active=1",
                    [],
                )
                .map_err(backend)
        })
    }

    /// Record a redacted escalation under the current authority fence.
    pub fn record_monitor_escalation(
        &self,
        id: &SessionId,
        epoch: i64,
        reason: &str,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection().execute(
                "INSERT INTO workflow_monitor_escalations(session_id,epoch,escalation_count,reason,snapshot_header)
                 SELECT a.session_id,a.epoch,1,?3,s.header_json FROM workflow_monitor_authority a
                 JOIN workflow_runtime_snapshots s ON s.session_id=a.session_id
                 WHERE a.session_id=?1 AND a.epoch=?2 AND a.active=1
                 ON CONFLICT(session_id) DO UPDATE SET epoch=excluded.epoch,escalation_count=workflow_monitor_escalations.escalation_count+1,reason=excluded.reason,snapshot_header=excluded.snapshot_header",
                params![id.as_str(), epoch, reason],
            ).map(|count| count == 1).map_err(backend)
        })
    }

    /// Whether an escalation still applies to the unchanged persisted session.
    pub fn monitor_escalation_unchanged(&self, id: &SessionId) -> Result<bool, StoreError> {
        self.transaction(|tx| tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_monitor_escalations e JOIN workflow_runtime_snapshots s ON s.session_id=e.session_id WHERE e.session_id=?1 AND e.snapshot_header=s.header_json)",
            params![id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend))
    }

    /// Acquire exclusive monitor authority. Returns `None` if already held.
    /// Authority must only be released after the prior monitor has drained.
    pub fn acquire_monitor(&self, id: &SessionId) -> Result<Option<MonitorAuthority>, StoreError> {
        self.immediate_transaction(|tx| {
            let conn = tx.connection();
            let exists: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_runtime_snapshots WHERE session_id=?1)",
                params![id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !exists { return Err(StoreError::NotFound); }
            conn.query_row(
                "INSERT INTO workflow_monitor_authority(session_id,epoch,active,intervention_count,restart_count)
                 VALUES(?1,1,1,0,0)
                 ON CONFLICT(session_id) DO UPDATE SET epoch=epoch+1,active=1
                 WHERE active=0 AND epoch < 9223372036854775807
                 RETURNING epoch,intervention_count,restart_count",
                params![id.as_str()], |row| Ok(MonitorAuthority { epoch: row.get(0)?, intervention_count: row.get(1)?, restart_count: row.get(2)? }),
            ).optional().map_err(backend)
        })
    }

    /// Release the exact epoch after its monitor has stopped.
    pub fn release_monitor(&self, id: &SessionId, epoch: i64) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection().execute(
                "UPDATE workflow_monitor_authority SET active=0 WHERE session_id=?1 AND epoch=?2 AND active=1",
                params![id.as_str(), epoch],
            ).map(|count| count == 1).map_err(backend)
        })
    }

    /// Reserve one restart atomically under the current fence and limit.
    pub fn reserve_monitor_restart(
        &self,
        id: &SessionId,
        epoch: i64,
        max: u32,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection().execute(
                "UPDATE workflow_monitor_authority SET restart_count=restart_count+1 WHERE session_id=?1 AND epoch=?2 AND active=1 AND restart_count < ?3",
                params![id.as_str(), epoch, i64::from(max)],
            ).map(|count| count == 1).map_err(backend)
        })
    }

    /// Record an intervention under the current fence.
    pub fn increment_monitor_intervention(
        &self,
        id: &SessionId,
        epoch: i64,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            tx.connection().execute(
                "UPDATE workflow_monitor_authority SET intervention_count=intervention_count+1 WHERE session_id=?1 AND epoch=?2 AND active=1 AND intervention_count < 9223372036854775807",
                params![id.as_str(), epoch],
            ).map(|count| count == 1).map_err(backend)
        })
    }
}
