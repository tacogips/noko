//! Durable answer delivery state. Launcher calls do not hold the task-store lock.
use rusqlite::{OptionalExtension, params};
use tokio::sync::Mutex;

use super::SubTaskStore;
use crate::rpc::AnswerResult;
use noko_sqlitex::SqlitexError;
use rusqlite::TransactionBehavior;

pub(super) fn answer_json(value: &serde_json::Value) -> Result<String, serde_json::Error> {
    let mut value = value.clone();
    value.sort_all_objects();
    serde_json::to_string(&value)
}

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
                    params![task, i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?, request, answer_json(&value).map_err(|_| rusqlite::Error::InvalidQuery)?],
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

#[cfg(test)]
mod canonical_answer_tests {
    #[test]
    fn answer_bytes_match_feature_off_order() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            super::answer_json(&value).unwrap(),
            r#"{"a":0,"z":{"a":2,"z":1}}"#
        );
    }

    fn store() -> (tempfile::TempDir, super::SubTaskStore) {
        let dir = tempfile::tempdir().unwrap();
        let db = crate::db::open(
            &dir.path()
                .canonicalize()
                .unwrap()
                .join("private")
                .join("mesh.sqlite"),
            &noko_clock::SystemClock,
        )
        .unwrap();
        (dir, super::SubTaskStore::new(db).unwrap())
    }

    #[test]
    fn answer_persistence_and_retry_use_sorted_bytes() {
        let (_dir, mut store) = store();
        store.admit("a", 1, 1).unwrap();
        store.record_request("a", 1, "r").unwrap();
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":0}"#).unwrap();
        assert_eq!(
            store.answer("a", 1, "r", &value).unwrap(),
            crate::rpc::AnswerResult::Resolved
        );
        let persisted: String = store.db.connection().query_row(
            "SELECT answer_json FROM sub_requests WHERE task_id='a' AND attempt_id=1 AND request_id='r'",
            [], |row| row.get(0),
        ).unwrap();
        assert_eq!(persisted, r#"{"a":0,"z":{"a":2,"z":1}}"#);
        let reordered: serde_json::Value =
            serde_json::from_str(r#"{"a":0,"z":{"a":2,"z":1}}"#).unwrap();
        assert_eq!(
            store.answer("a", 1, "r", &reordered).unwrap(),
            crate::rpc::AnswerResult::AlreadyResolved
        );
    }

    #[tokio::test]
    async fn escalation_outbox_preserves_typed_order_and_sorts_kind() {
        use noko_orchestrator::{launcher::DroneSignal, state::EscalationKind};
        let (_dir, mut store) = store();
        store.admit("a", 1, 1).unwrap();
        let redactor = noko_redact::Redactor::new();
        let ctx = super::super::SubSignalContext {
            task: "a",
            attempt: 1,
            target: "main",
            epoch: 1,
            now_ms: 0,
            outbox_capacity: 1,
            wait_user_timeout_ms: 100,
            redactor: &redactor,
            progress: None,
        };
        super::super::handle_sub_signal(
            &mut store,
            &ctx,
            DroneSignal::Escalation {
                request_id: "r".parse().unwrap(),
                kind: EscalationKind::Question {
                    prompt: "p".into(),
                    options: vec!["x".into()],
                },
            },
        )
        .await
        .unwrap();
        let payload: String = store
            .db
            .connection()
            .query_row(
                "SELECT payload_json FROM outbox WHERE task_id='a' AND request_id='r'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(
            payload,
            r#"{"task_id":"a","attempt_id":1,"request_id":"r","kind":{"Question":{"options":["x"],"prompt":"p"}},"epoch":1}"#
        );
    }

    struct FailingAnswerLauncher;

    impl noko_orchestrator::launcher::DroneLauncher for FailingAnswerLauncher {
        fn launch<'a>(
            &'a self,
            _plan: &'a noko_orchestrator::caps::ResolvedLaunchPlan,
            _sink: noko_orchestrator::launcher::DroneEventSink,
            _cancellation: tokio_util::sync::CancellationToken,
        ) -> noko_orchestrator::launcher::BoxFuture<
            'a,
            Result<
                noko_orchestrator::launcher::LaunchOutcome,
                noko_orchestrator::launcher::LaunchError,
            >,
        > {
            Box::pin(async { Err(noko_orchestrator::launcher::LaunchError("unused".into())) })
        }

        fn answer<'a>(
            &'a self,
            _drone: noko_orchestrator::ids::DroneId,
            _attempt: noko_orchestrator::ids::AttemptId,
            _request: noko_orchestrator::ids::EscalationRequestId,
            _answer: noko_orchestrator::state::EscalationAnswer,
        ) -> noko_orchestrator::launcher::BoxFuture<
            'a,
            Result<(), noko_orchestrator::launcher::LaunchError>,
        > {
            Box::pin(async { Err(noko_orchestrator::launcher::LaunchError("injected".into())) })
        }
    }

    #[tokio::test]
    async fn forward_answer_failure_rolls_back_for_retry() {
        use noko_orchestrator::{launcher::testing::ScriptedLauncher, state::EscalationAnswer};
        let (_dir, mut store) = store();
        let task = format!("main/{}", uuid::Uuid::now_v7());
        store.admit(&task, 1, 1).unwrap();
        store.record_request(&task, 1, "request").unwrap();
        let answer = EscalationAnswer::Text("yes".into());
        assert!(
            super::forward_answer_once(
                &mut store,
                &FailingAnswerLauncher,
                &task,
                1,
                "request",
                answer.clone()
            )
            .await
            .is_err()
        );
        let saved: Option<String> = store.db.connection().query_row(
            "SELECT answer_json FROM sub_requests WHERE task_id=?1 AND attempt_id=1 AND request_id='request'",
            [&task], |row| row.get(0),
        ).unwrap();
        assert_eq!(saved, None);
        let launcher = ScriptedLauncher::default();
        assert_eq!(
            super::forward_answer_once(&mut store, &launcher, &task, 1, "request", answer)
                .await
                .unwrap(),
            crate::rpc::AnswerResult::Resolved
        );
        assert_eq!(launcher.answers.lock().unwrap().len(), 1);
    }
}
