//! Durable refusal fences for uncertain deliveries.
use super::SubTaskStore;
use noko_sqlitex::SqlitexError;
use rusqlite::{TransactionBehavior, params};

pub(crate) const REFUSAL_MIGRATION_SQL: &str = "CREATE TABLE IF NOT EXISTS sub_refusals (task_id TEXT NOT NULL, attempt_id INTEGER NOT NULL, PRIMARY KEY(task_id, attempt_id));";

impl SubTaskStore {
    /// Atomically resolve an attempt or fence a missing attempt against late delivery.
    pub fn query_or_refuse(
        &mut self,
        task: &str,
        attempt: u64,
    ) -> Result<crate::rpc::QueryAttemptResult, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                let c = tx.connection();
                let accepted: bool = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2)",
                    params![task, attempt],
                    |r| r.get(0),
                )?;
                if accepted {
                    return Ok(crate::rpc::QueryAttemptResult::Accepted);
                }
                c.execute(
                    "INSERT OR IGNORE INTO sub_refusals VALUES (?1,?2)",
                    params![task, attempt],
                )?;
                Ok(crate::rpc::QueryAttemptResult::Rejected)
            })
    }

    /// Check whether a particular attempt has been fenced.
    pub fn is_refused(&self, task: &str, attempt: u64) -> Result<bool, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        Ok(self.db.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM sub_refusals WHERE task_id=?1 AND attempt_id=?2)",
            params![task, attempt],
            |r| r.get(0),
        )?)
    }

    /// Check the refusal and admission records together while the store is locked.
    pub fn existing_attempt(
        &self,
        task: &str,
        attempt: u64,
    ) -> Result<Option<crate::rpc::DelegateAck>, SqlitexError> {
        if self.is_refused(task, attempt)? {
            return Ok(Some(crate::rpc::DelegateAck::Rejected(
                crate::rpc::RejectReason::Overloaded,
            )));
        }
        self.existing(task)
    }

    /// Record a refused attempt unless it was already admitted.
    pub fn refuse(
        &mut self,
        task: &str,
        attempt: u64,
    ) -> Result<crate::rpc::QueryAttemptResult, SqlitexError> {
        self.query_or_refuse(task, attempt)
    }

    /// Release a queued attempt and fence it against replay.
    pub fn refuse_queued(&mut self, task: &str, attempt: u64) -> Result<(), SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                tx.connection().execute(
                    "DELETE FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2 AND phase='queued'",
                    params![task, attempt],
                )?;
                tx.connection().execute(
                    "INSERT OR IGNORE INTO sub_refusals VALUES (?1,?2)",
                    params![task, attempt],
                )?;
                Ok(())
            })
    }
    /// Release an admission when preparation fails before execution begins.
    pub fn discard_queued(&mut self, task: &str, attempt: u64) -> Result<(), SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                tx.connection().execute(
                    "DELETE FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2 AND phase='queued'",
                    params![task, attempt],
                )?;
                Ok(())
            })
    }
}
