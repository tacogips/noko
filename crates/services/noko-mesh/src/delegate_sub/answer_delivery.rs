//! Durable answer delivery state. Launcher calls do not hold the task-store lock.
use rusqlite::{OptionalExtension, params};
use tokio::sync::Mutex;

use super::SubTaskStore;
use crate::rpc::AnswerResult;
use noko_sqlitex::SqlitexError;
use rusqlite::TransactionBehavior;

pub(super) async fn forward_answer(
    store: &Mutex<SubTaskStore>,
    delivery_gate: &Mutex<()>,
    launcher: &dyn noko_orchestrator::launcher::DroneLauncher,
    task: &str,
    attempt: u64,
    request: &str,
    answer: noko_orchestrator::state::EscalationAnswer,
) -> Result<AnswerResult, AnswerForwardError> {
    let task_id: crate::ids::MeshTaskId = task
        .parse()
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let attempt_id = noko_orchestrator::ids::AttemptId::try_from(attempt)
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let request_id = request
        .parse()
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let attempt_db = i64::try_from(attempt).map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let _delivery = delivery_gate.lock().await;
    let result = {
        let mut store = store.lock().await;
        let result = store.answer(task, attempt, request, &serde_json::to_value(&answer)?)?;
        if !matches!(
            result,
            AnswerResult::Resolved | AnswerResult::AlreadyResolved
        ) {
            return Ok(result);
        }
        store.db.connection().execute(
            "INSERT OR IGNORE INTO sub_answer_delivery(task_id,attempt_id,request_id) VALUES (?1,?2,?3)",
            params![task, attempt_db, request],
        ).map_err(noko_sqlitex::SqlitexError::from)?;
        let delivered: Option<bool> = store.db.connection().query_row(
            "SELECT delivered FROM sub_answer_delivery WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3",
            params![task, attempt_db, request], |row| row.get(0),
        ).optional().map_err(noko_sqlitex::SqlitexError::from)?;
        if delivered == Some(true) {
            return Ok(result);
        }
        result
    };
    launcher
        .answer(task_id.drone, attempt_id, request_id, answer)
        .await?;
    let store = store.lock().await;
    store.db.connection().execute(
        "UPDATE sub_answer_delivery SET delivered=1 WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3",
        params![task, attempt_db, request],
    ).map_err(noko_sqlitex::SqlitexError::from)?;
    let _ = result;
    Ok(AnswerResult::Resolved)
}

/// Failure while resolving or forwarding an answer to the launcher.
#[derive(Debug, thiserror::Error)]
pub enum AnswerForwardError {
    #[error(transparent)]
    Storage(#[from] SqlitexError),
    #[error(transparent)]
    Launch(#[from] noko_orchestrator::launcher::LaunchError),
    #[error("invalid answer identity")]
    InvalidIdentity,
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

/// Resolve an answer once and forward the winning value to the launcher.
/// Calls are serialized by the caller's store lock. A failed launcher call is
/// rolled back so that Main can retry. A crash between persistence and delivery
/// still requires restart reconciliation.
pub async fn forward_answer_once(
    store: &mut SubTaskStore,
    launcher: &dyn noko_orchestrator::launcher::DroneLauncher,
    task: &str,
    attempt: u64,
    request: &str,
    answer: noko_orchestrator::state::EscalationAnswer,
) -> Result<AnswerResult, AnswerForwardError> {
    let task_id: crate::ids::MeshTaskId = task
        .parse()
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let attempt_id = noko_orchestrator::ids::AttemptId::try_from(attempt)
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let request_id = request
        .parse()
        .map_err(|_| AnswerForwardError::InvalidIdentity)?;
    let value = serde_json::to_value(&answer)?;
    let result = store.answer(task, attempt, request, &value)?;
    if result == AnswerResult::Resolved
        && let Err(error) = launcher
            .answer(task_id.drone, attempt_id, request_id, answer)
            .await
    {
        store.db.with_transaction(TransactionBehavior::Immediate, |tx| {
                tx.connection().execute(
                    "UPDATE sub_requests SET answer_json=NULL WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3 AND answer_json=?4",
                    params![task, i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?, request, serde_json::to_string(&value).map_err(|_| rusqlite::Error::InvalidQuery)?],
                )?;
                Ok::<_, SqlitexError>(())
            })?;
        return Err(error.into());
    }
    Ok(result)
}

/// Retry persisted, unacknowledged answers after a launcher restarts.
/// Launcher answer handling must be idempotent across the crash window between
/// successful delivery and recording its acknowledgement.
pub async fn reconcile_answers(
    store: &Mutex<SubTaskStore>,
    delivery_gate: &Mutex<()>,
    launcher: &dyn noko_orchestrator::launcher::DroneLauncher,
) -> Result<usize, AnswerForwardError> {
    let pending = {
        let store = store.lock().await;
        let mut statement = store.db.connection().prepare(
            "SELECT r.task_id,r.attempt_id,r.request_id,r.answer_json FROM sub_requests r LEFT JOIN sub_answer_delivery d ON d.task_id=r.task_id AND d.attempt_id=r.attempt_id AND d.request_id=r.request_id WHERE r.answer_json IS NOT NULL AND COALESCE(d.delivered,0)=0"
        ).map_err(SqlitexError::from)?;
        statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            })
            .map_err(SqlitexError::from)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(SqlitexError::from)?
    };
    let count = pending.len();
    for (task, attempt, request, answer) in pending {
        forward_answer(
            store,
            delivery_gate,
            launcher,
            &task,
            u64::try_from(attempt).map_err(|_| AnswerForwardError::InvalidIdentity)?,
            &request,
            serde_json::from_str(&answer)?,
        )
        .await?;
    }
    Ok(count)
}
