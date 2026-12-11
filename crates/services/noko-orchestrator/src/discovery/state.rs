use super::DiscoveryError;
use noko_tasks::TopicId;
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::{path::Path, sync::Mutex, time::Duration};

#[derive(Debug)]
pub(super) enum CycleReservation {
    Reserved(u32),
    Skipped,
    BudgetExhausted,
    Stopped,
}

/// Durable shared autonomous-session token and kill-switch authority.
/// All roles must reserve their maximum token usage through this authority.
pub struct DiscoveryState {
    db: Mutex<Connection>,
}
impl DiscoveryState {
    /// Open or initialize one session. Existing limits and consumption are preserved.
    pub fn open(path: &Path, token_budget: u64) -> Result<Self, DiscoveryError> {
        let db = Connection::open(path)?;
        db.busy_timeout(Duration::from_secs(5))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS session_budget (id INTEGER PRIMARY KEY CHECK(id=1), budget INTEGER NOT NULL, used INTEGER NOT NULL, killed INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS discovery_cycles (topic TEXT PRIMARY KEY, used INTEGER NOT NULL, tip TEXT NOT NULL); CREATE TABLE IF NOT EXISTS discovery_cycle_times (topic TEXT PRIMARY KEY, reserved_at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS discovery_escalations (topic TEXT PRIMARY KEY, reserved_at INTEGER NOT NULL);")?;
        let budget = i64::try_from(token_budget)
            .map_err(|_| DiscoveryError::Invalid("token budget overflow"))?;
        db.execute(
            "INSERT OR IGNORE INTO session_budget VALUES (1, ?1, 0, 0)",
            [budget],
        )?;
        Ok(Self { db: Mutex::new(db) })
    }
    pub fn stop(&self) -> Result<(), DiscoveryError> {
        self.db
            .lock()
            .map_err(|_| DiscoveryError::Poisoned)?
            .execute("UPDATE session_budget SET killed=1 WHERE id=1", [])?;
        Ok(())
    }
    pub fn stopped(&self) -> Result<bool, DiscoveryError> {
        Ok(self
            .db
            .lock()
            .map_err(|_| DiscoveryError::Poisoned)?
            .query_row("SELECT killed FROM session_budget WHERE id=1", [], |r| {
                r.get(0)
            })?)
    }
    /// Reserve a maximum token amount before any autonomous role begins work.
    pub fn reserve_tokens(&self, amount: u64) -> Result<bool, DiscoveryError> {
        let n = i64::try_from(amount)
            .map_err(|_| DiscoveryError::Invalid("token reservation overflow"))?;
        if n == 0 {
            return Err(DiscoveryError::Invalid("zero token reservation"));
        }
        Ok(self.db.lock().map_err(|_| DiscoveryError::Poisoned)?.execute("UPDATE session_budget SET used=used+?1 WHERE id=1 AND killed=0 AND ?1<=budget-used", [n])? == 1)
    }
    /// Atomically suppress repeated stalled-backlog notifications for five minutes.
    pub(super) fn reserve_escalation(
        &self,
        topic: &TopicId,
        now: i64,
    ) -> Result<bool, DiscoveryError> {
        let db = self.db.lock().map_err(|_| DiscoveryError::Poisoned)?;
        Ok(db.execute(
            "INSERT INTO discovery_escalations(topic,reserved_at) VALUES (?1,?2) ON CONFLICT(topic) DO UPDATE SET reserved_at=excluded.reserved_at WHERE discovery_escalations.reserved_at <= excluded.reserved_at - 300",
            params![topic.as_str(), now],
        )? == 1)
    }
    pub(super) fn release_escalation(
        &self,
        topic: &TopicId,
        now: i64,
    ) -> Result<(), DiscoveryError> {
        self.db
            .lock()
            .map_err(|_| DiscoveryError::Poisoned)?
            .execute(
                "DELETE FROM discovery_escalations WHERE topic=?1 AND reserved_at=?2",
                params![topic.as_str(), now],
            )?;
        Ok(())
    }
    pub fn cycles_used(&self, topic: &TopicId) -> Result<u32, DiscoveryError> {
        Ok(self
            .db
            .lock()
            .map_err(|_| DiscoveryError::Poisoned)?
            .query_row(
                "SELECT used FROM discovery_cycles WHERE topic=?1",
                [topic.as_str()],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0))
    }
    /// Most recent durable cycle reservation, in Unix seconds.
    pub fn last_cycle_at(&self, topic: &TopicId) -> Result<Option<i64>, DiscoveryError> {
        Ok(self
            .db
            .lock()
            .map_err(|_| DiscoveryError::Poisoned)?
            .query_row(
                "SELECT reserved_at FROM discovery_cycle_times WHERE topic=?1",
                [topic.as_str()],
                |row| row.get(0),
            )
            .optional()?)
    }
    pub(super) fn reserve_cycle(
        &self,
        topic: &TopicId,
        tip: &str,
        max: u32,
        tokens: u64,
    ) -> Result<CycleReservation, DiscoveryError> {
        let n = i64::try_from(tokens)
            .map_err(|_| DiscoveryError::Invalid("token reservation overflow"))?;
        if n == 0 {
            return Err(DiscoveryError::Invalid("zero token reservation"));
        }
        let mut db = self.db.lock().map_err(|_| DiscoveryError::Poisoned)?;
        let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let previous: Option<(u32, String)> = tx
            .query_row(
                "SELECT used,tip FROM discovery_cycles WHERE topic=?1",
                [topic.as_str()],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let used = previous.as_ref().map_or(0, |p| p.0);
        if used >= max || previous.as_ref().is_some_and(|p| p.1 == tip) {
            return Ok(CycleReservation::Skipped);
        }
        if tx.execute(
            "UPDATE session_budget SET used=used+?1 WHERE id=1 AND killed=0 AND ?1<=budget-used",
            [n],
        )? != 1
        {
            let killed: bool =
                tx.query_row("SELECT killed FROM session_budget WHERE id=1", [], |r| {
                    r.get(0)
                })?;
            return Ok(if killed {
                CycleReservation::Stopped
            } else {
                CycleReservation::BudgetExhausted
            });
        }
        let cycle = used + 1;
        tx.execute("INSERT INTO discovery_cycles(topic,used,tip) VALUES (?1,?2,?3) ON CONFLICT(topic) DO UPDATE SET used=excluded.used,tip=excluded.tip", params![topic.as_str(),cycle,tip])?;
        tx.execute("INSERT INTO discovery_cycle_times(topic,reserved_at) VALUES (?1,unixepoch()) ON CONFLICT(topic) DO UPDATE SET reserved_at=excluded.reserved_at", [topic.as_str()])?;
        tx.commit()?;
        Ok(CycleReservation::Reserved(cycle))
    }
}
