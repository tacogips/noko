//! Durable primitives for Sub-side delegation.
//!
//! Admission records reserve capacity in the same SQLite transaction that
//! decides whether the request may enter.  Callers must arrange execution and
//! terminal delivery before exposing these primitives as an RPC handler.

use std::{io, path::PathBuf};

mod answer_delivery;
pub use answer_delivery::{AnswerForwardError, forward_answer_once};
mod executor;
mod outbox_transport;
mod prepare_failure;
pub use executor::{MeshProgress, SubExecutor, flush_while_ready};
pub use outbox_transport::MeshSubOutboxTransport;

use noko_sqlitex::{Database, SqlitexError};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde_json::Value;

use crate::{
    framing::ArtifactHeader,
    rpc::{AnswerResult, DelegateAck, RejectReason, WorkspaceSpec},
};

pub(crate) const MIGRATION_SQL: &str = "
CREATE TABLE IF NOT EXISTS sub_tasks (
 task_id TEXT PRIMARY KEY, attempt_id INTEGER NOT NULL,
 phase TEXT NOT NULL, terminal_status TEXT
);
CREATE TABLE IF NOT EXISTS sub_requests (
 task_id TEXT NOT NULL, attempt_id INTEGER NOT NULL, request_id TEXT NOT NULL,
 answer_json TEXT, PRIMARY KEY(task_id, attempt_id, request_id),
 FOREIGN KEY(task_id) REFERENCES sub_tasks(task_id)
);
CREATE TABLE IF NOT EXISTS sub_result_spill (
 target_env TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id TEXT NOT NULL, op TEXT NOT NULL, request_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 attempts INTEGER NOT NULL, max_attempts INTEGER NOT NULL, next_attempt_at INTEGER NOT NULL, created_at INTEGER NOT NULL,
 PRIMARY KEY(target_env, task_id, attempt_id, op, request_id)
);
CREATE TABLE IF NOT EXISTS sub_answer_delivery (
 task_id TEXT NOT NULL, attempt_id INTEGER NOT NULL, request_id TEXT NOT NULL,
 delivered INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(task_id, attempt_id, request_id)
);
CREATE TABLE IF NOT EXISTS sub_request_deadlines (
 task_id TEXT NOT NULL, attempt_id INTEGER NOT NULL, request_id TEXT NOT NULL, deadline_ms INTEGER NOT NULL,
 PRIMARY KEY(task_id,attempt_id,request_id)
);
";

mod refusal;
pub(crate) use refusal::REFUSAL_MIGRATION_SQL;
/// A workspace materializer supplied by the composition layer.
pub trait WorkspaceImporter: Send + Sync {
    /// Prepare the workspace for a particular delegated attempt.
    fn prepare<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
        spec: &'a WorkspaceSpec,
        artifacts: &'a [ArtifactHeader],
    ) -> crate::identity::BoxFuture<'a, io::Result<PathBuf>>;
    /// Persist a verified incoming workspace artifact.
    fn stage_artifact(&self, _header: &ArtifactHeader, _bytes: &[u8]) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "workspace staging unavailable",
        ))
    }
    /// Read a durable result artifact for delivery after a reconnect.
    fn read_result_artifact(&self, _header: &ArtifactHeader) -> io::Result<Vec<u8>> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "workspace result unavailable",
        ))
    }
    /// Return a patch artifact when execution changed the workspace.
    fn result_patch<'a>(
        &'a self,
        task: &'a str,
        attempt: u64,
        workspace: &'a std::path::Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<Option<ArtifactHeader>>>;
}

/// Importer that permits only delegations without a workspace.
pub struct NoWorkspace;
impl WorkspaceImporter for NoWorkspace {
    fn prepare<'a>(
        &'a self,
        _task: &'a str,
        _attempt: u64,
        spec: &'a WorkspaceSpec,
        artifacts: &'a [ArtifactHeader],
    ) -> crate::identity::BoxFuture<'a, io::Result<PathBuf>> {
        Box::pin(async move {
            if spec.mode != crate::rpc::WorkspaceMode::None
                || !artifacts.is_empty()
                || spec.has_patch
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "workspace unavailable",
                ));
            }
            Ok(PathBuf::new())
        })
    }
    fn result_patch<'a>(
        &'a self,
        _task: &'a str,
        _attempt: u64,
        _workspace: &'a std::path::Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<Option<ArtifactHeader>>> {
        Box::pin(async { Ok(None) })
    }
}

/// Persistence for the admission and answer state machines.
pub struct SubTaskStore {
    db: Database,
}
impl SubTaskStore {
    /// Open a store, initializing its schema if needed.
    pub fn new(mut db: Database) -> Result<Self, SqlitexError> {
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.connection().execute_batch(MIGRATION_SQL)?;
            tx.connection().execute_batch(REFUSAL_MIGRATION_SQL)?;
            Ok::<_, SqlitexError>(())
        })?;
        Ok(Self { db })
    }

    /// Look up a previously admitted task before checking current requirements.
    pub fn existing(&self, task: &str) -> Result<Option<DelegateAck>, SqlitexError> {
        let row: Option<(String, Option<String>)> = self
            .db
            .connection()
            .query_row(
                "SELECT phase, terminal_status FROM sub_tasks WHERE task_id=?1",
                [task],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        row.map(|(phase, status)| {
            if phase == "terminal" {
                Ok(DelegateAck::ReplayTerminal {
                    status: status.ok_or(rusqlite::Error::InvalidQuery)?,
                })
            } else {
                Ok(DelegateAck::DuplicateInFlight)
            }
        })
        .transpose()
    }

    /// Atomically deduplicate a task and reserve a slot for a new attempt.
    /// The ingress, requirements, and bundle-binding checks must occur first.
    pub fn admit(
        &mut self,
        task: &str,
        attempt: u64,
        max_drones: u64,
    ) -> Result<DelegateAck, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db
            .with_transaction(TransactionBehavior::Immediate, |tx| {
                let c = tx.connection();
                let refused: bool = c.query_row(
                    "SELECT EXISTS(SELECT 1 FROM sub_refusals WHERE task_id=?1 AND attempt_id=?2)",
                    params![task, attempt],
                    |r| r.get(0),
                )?;
                if refused {
                    return Ok(DelegateAck::Rejected(RejectReason::Overloaded));
                }
                let existing: Option<(String, Option<String>)> = c
                    .query_row(
                        "SELECT phase, terminal_status FROM sub_tasks WHERE task_id=?1",
                        [task],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?;
                if let Some((phase, status)) = existing {
                    return Ok(if phase == "terminal" {
                        DelegateAck::ReplayTerminal {
                            status: status.ok_or(rusqlite::Error::InvalidQuery)?,
                        }
                    } else {
                        DelegateAck::DuplicateInFlight
                    });
                }
                let overflow: bool =
                    c.query_row("SELECT EXISTS(SELECT 1 FROM sub_result_spill)", [], |r| {
                        r.get(0)
                    })?;
                if overflow {
                    c.execute(
                        "INSERT OR IGNORE INTO sub_refusals VALUES (?1,?2)",
                        params![task, attempt],
                    )?;
                    return Ok(DelegateAck::Rejected(RejectReason::Overloaded));
                }
                let active: i64 = c.query_row(
                    "SELECT COUNT(*) FROM sub_tasks WHERE phase != 'terminal'",
                    [],
                    |r| r.get(0),
                )?;
                if u64::try_from(active).unwrap_or(u64::MAX) >= max_drones {
                    c.execute(
                        "INSERT OR IGNORE INTO sub_refusals VALUES (?1,?2)",
                        params![task, attempt],
                    )?;
                    return Ok(DelegateAck::Rejected(RejectReason::Overloaded));
                }
                c.execute(
                    "INSERT INTO sub_tasks(task_id,attempt_id,phase) VALUES (?1,?2,'queued')",
                    params![task, attempt],
                )?;
                Ok(DelegateAck::Accepted)
            })
    }

    /// Record a pending escalation for a known attempt.
    pub fn record_request(
        &mut self,
        task: &str,
        attempt: u64,
        request: &str,
    ) -> Result<bool, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| Ok(tx.connection().execute(
            "INSERT OR IGNORE INTO sub_requests(task_id,attempt_id,request_id) SELECT task_id,attempt_id,?3 FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2 AND phase != 'terminal'",
            params![task, attempt, request])? > 0))
    }

    /// Persist a pending escalation and its pre-redacted outbox message together.
    /// A full queue rejects the operation without leaving an orphan request.
    pub fn stage_escalation(
        &mut self,
        entry: &crate::outbox::Entry,
        max_size: usize,
    ) -> Result<crate::outbox::EnqueueOutcome, SqlitexError> {
        self.stage_escalation_until(entry, max_size, None)
    }

    /// Stage an escalation together with its optional absolute timeout.
    pub fn stage_escalation_until(
        &mut self,
        entry: &crate::outbox::Entry,
        max_size: usize,
        deadline_ms: Option<i64>,
    ) -> Result<crate::outbox::EnqueueOutcome, SqlitexError> {
        use crate::outbox::{EnqueueOutcome, OutboxOp};
        let key = &entry.key;
        if key.op != OutboxOp::DroneEscalate || key.request_id.is_empty() {
            return Err(rusqlite::Error::InvalidQuery.into());
        }
        let attempt = key
            .attempt_id
            .parse::<i64>()
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let known: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2 AND phase != 'terminal')", params![key.task_id, attempt], |r| r.get(0))?;
            if !known { return Err(rusqlite::Error::InvalidQuery.into()); }
            let exists: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM sub_requests WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3)", params![key.task_id, attempt, key.request_id], |r| r.get(0))?;
            if exists { return Ok(EnqueueOutcome::Duplicate); }
            let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [&key.target_env], |r| r.get(0))?;
            if u64::try_from(count).unwrap_or(u64::MAX) >= u64::try_from(max_size).unwrap_or(u64::MAX) { return Ok(EnqueueOutcome::Full); }
            c.execute("INSERT INTO sub_requests(task_id,attempt_id,request_id) VALUES (?1,?2,?3)", params![key.task_id, attempt, key.request_id])?;
            if let Some(deadline) = deadline_ms {
                c.execute("INSERT INTO sub_request_deadlines VALUES (?1,?2,?3,?4)", params![key.task_id, attempt, key.request_id, deadline])?;
            }
            c.execute("INSERT INTO outbox VALUES (?1,?2,?3,'drone_escalate',?4,?5,?6,?7,?8,?9)", params![key.target_env, key.task_id, key.attempt_id, key.request_id, entry.payload_json, entry.attempts, entry.max_attempts, entry.next_attempt_at, entry.created_at])?;
            Ok(EnqueueOutcome::Enqueued)
        })
    }

    /// Claim an expired pending request and transition its running attempt to
    /// cancelling. The caller must cancel the token, await teardown, and then
    /// commit a WaitUserTimeout result before releasing its slot.
    pub fn claim_expired_wait(
        &mut self,
        task: &str,
        attempt: u64,
        now_ms: i64,
    ) -> Result<bool, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let expired: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM sub_requests r JOIN sub_request_deadlines d ON d.task_id=r.task_id AND d.attempt_id=r.attempt_id AND d.request_id=r.request_id WHERE r.task_id=?1 AND r.attempt_id=?2 AND r.answer_json IS NULL AND d.deadline_ms<=?3)", params![task, attempt, now_ms], |r| r.get(0))?;
            if !expired { return Ok(false); }
            let claimed = c.execute("UPDATE sub_tasks SET phase='cancelling' WHERE task_id=?1 AND attempt_id=?2 AND phase='running'", params![task, attempt])? == 1;
            if claimed {
                c.execute("DELETE FROM sub_requests WHERE task_id=?1 AND attempt_id=?2 AND answer_json IS NULL AND request_id IN (SELECT request_id FROM sub_request_deadlines WHERE task_id=?1 AND attempt_id=?2 AND deadline_ms<=?3)", params![task, attempt, now_ms])?;
            }
            Ok(claimed)
        })
    }

    /// Queue a result and release its slot in one transaction. The caller must
    /// first commit its output and any workspace patch to durable local storage.
    pub fn stage_result(
        &mut self,
        entry: &crate::outbox::Entry,
        max_size: usize,
    ) -> Result<crate::outbox::EnqueueOutcome, SqlitexError> {
        use crate::outbox::{EnqueueOutcome, OutboxOp};
        let key = &entry.key;
        let result: crate::rpc::ResultParams =
            serde_json::from_str(&entry.payload_json).map_err(|_| rusqlite::Error::InvalidQuery)?;
        if key.op != OutboxOp::DroneResult
            || !key.request_id.is_empty()
            || key.task_id != result.task_id
            || key.attempt_id != result.attempt_id.to_string()
            || result.output.task_id != result.task_id
            || result.output.attempt_id != result.attempt_id
            || result.output.purpose != crate::framing::ArtifactPurpose::Output
            || result.patch.as_ref().is_some_and(|p| {
                p.task_id != result.task_id
                    || p.attempt_id != result.attempt_id
                    || p.purpose != crate::framing::ArtifactPurpose::Patch
            })
        {
            return Err(rusqlite::Error::InvalidQuery.into());
        }
        let attempt =
            i64::try_from(result.attempt_id).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let phase: Option<String> = c.query_row("SELECT phase FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2", params![key.task_id, attempt], |r| r.get(0)).optional()?;
            let Some(phase) = phase else { return Err(rusqlite::Error::InvalidQuery.into()); };
            if phase == "terminal" { return Ok(EnqueueOutcome::Duplicate); }
            let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [&key.target_env], |r| r.get(0))?;
            let sql = if u64::try_from(count).unwrap_or(u64::MAX) >= u64::try_from(max_size).unwrap_or(u64::MAX) {
                "INSERT INTO sub_result_spill VALUES (?1,?2,?3,'drone_result',?4,?5,?6,?7,?8,?9)"
            } else {
                "INSERT INTO outbox VALUES (?1,?2,?3,'drone_result',?4,?5,?6,?7,?8,?9)"
            };
            c.execute(sql, params![key.target_env,key.task_id,key.attempt_id,key.request_id,entry.payload_json,entry.attempts,entry.max_attempts,entry.next_attempt_at,entry.created_at])?;
            c.execute("UPDATE sub_tasks SET phase='terminal',terminal_status=?3 WHERE task_id=?1 AND attempt_id=?2", params![key.task_id, attempt, result.receipt.status])?;
            Ok(EnqueueOutcome::Enqueued)
        })
    }

    /// Atomically resolve an escalation, matching the Lean answer transition.
    pub fn answer(
        &mut self,
        task: &str,
        attempt: u64,
        request: &str,
        answer: &Value,
    ) -> Result<AnswerResult, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        let answer_json =
            answer_delivery::answer_json(answer).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let current: Option<i64> = c.query_row("SELECT attempt_id FROM sub_tasks WHERE task_id=?1", [task], |r| r.get(0)).optional()?;
            match current {
                None => return Ok(AnswerResult::UnknownTask),
                Some(current) if current != attempt => return Ok(AnswerResult::StaleAttempt),
                Some(_) => {}
            }
            let previous: Option<Option<String>> = c.query_row("SELECT answer_json FROM sub_requests WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3", params![task, attempt, request], |r| r.get(0)).optional()?;
            match previous {
                None => Ok(AnswerResult::NotPending),
                Some(Some(value)) if value == answer_json => Ok(AnswerResult::AlreadyResolved),
                Some(Some(_)) => Ok(AnswerResult::Conflict),
                Some(None) => {
                    c.execute("UPDATE sub_requests SET answer_json=?4 WHERE task_id=?1 AND attempt_id=?2 AND request_id=?3", params![task, attempt, request, answer_json])?;
                    Ok(AnswerResult::Resolved)
                }
            }
        })
    }
    /// Transition a queued task to running before starting its process.
    pub fn start(&mut self, task: &str, attempt: u64) -> Result<bool, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| Ok(tx.connection().execute(
            "UPDATE sub_tasks SET phase='running' WHERE task_id=?1 AND attempt_id=?2 AND phase='queued'",
            params![task, attempt])? == 1))
    }

    /// Apply the cancellation state machine. A running process cannot be
    /// acknowledged until a later call confirms its teardown.
    pub fn cancel(
        &mut self,
        task: &str,
        attempt: u64,
        teardown_confirmed: bool,
        stopped_at_ms: u64,
    ) -> Result<crate::rpc::CancelResult, SqlitexError> {
        use crate::rpc::CancelResult;
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let phase: Option<String> = c.query_row("SELECT phase FROM sub_tasks WHERE task_id=?1 AND attempt_id=?2", params![task, attempt], |r| r.get(0)).optional()?;
            let Some(phase) = phase else { return Ok(CancelResult::UnknownTask); };
            match phase.as_str() {
                "terminal" => Ok(CancelResult::AlreadyTerminal),
                "queued" => {
                    c.execute("UPDATE sub_tasks SET phase='terminal',terminal_status='Cancelled' WHERE task_id=?1 AND attempt_id=?2", params![task, attempt])?;
                    Ok(CancelResult::CancelAck { stopped_at_ms })
                }
                "running" => {
                    c.execute("UPDATE sub_tasks SET phase='cancelling' WHERE task_id=?1 AND attempt_id=?2", params![task, attempt])?;
                    Ok(CancelResult::CancelPending)
                }
                "cancelling" if teardown_confirmed => {
                    c.execute("UPDATE sub_tasks SET phase='terminal',terminal_status='Cancelled' WHERE task_id=?1 AND attempt_id=?2", params![task, attempt])?;
                    Ok(CancelResult::CancelAck { stopped_at_ms })
                }
                "cancelling" => Ok(CancelResult::CancelPending),
                _ => Err(rusqlite::Error::InvalidQuery.into()),
            }
        })
    }

    /// Mark a stopped attempt terminal, releasing its admission slot.
    pub fn finish(&mut self, task: &str, attempt: u64, status: &str) -> Result<bool, SqlitexError> {
        let attempt = i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?;
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| Ok(tx.connection().execute(
            "UPDATE sub_tasks SET phase='terminal',terminal_status=?3 WHERE task_id=?1 AND attempt_id=?2 AND phase != 'terminal'",
            params![task, attempt, status])? == 1))
    }
}

/// Validate authenticated delegation authority and the origin encoded in its task ID.
pub fn check_delegate_ingress(
    ingress: &crate::ingress::MeshIngress,
    peer_env: &str,
    request: &crate::rpc::DelegateParams,
) -> Result<(), crate::ingress::IngressRejection> {
    use crate::ingress::IngressRejection;
    if ingress.method != crate::rpc::WireMethod::DroneDelegate
        || ingress.msg_epoch != request.epoch
        || ingress.hop_count != request.hop_count
    {
        return Err(IngressRejection::RoleForbidden);
    }
    crate::ingress::check_mesh_v2_ingress(ingress)?;
    let task: crate::ids::MeshTaskId = request
        .task_id
        .parse()
        .map_err(|_| IngressRejection::RoleForbidden)?;
    if task.origin.to_string() != peer_env {
        return Err(IngressRejection::RoleForbidden);
    }
    Ok(())
}

/// Fail closed when requested capabilities or quota are unavailable.
pub fn check_requirements(
    request: &crate::rpc::DelegateParams,
    config: &crate::telemetry::CapabilityConfig,
    quotas: &[crate::rpc::AiQuotaHeadroom],
    cache: &crate::bundle::BundleCache,
    peer: &str,
) -> Result<(), RejectReason> {
    let (tags, capabilities) = config.tags().map_err(|_| RejectReason::PolicyBlocked)?;
    if request.required_tags.iter().any(|tag| !tags.contains(tag)) {
        return Err(RejectReason::PolicyBlocked);
    }
    for capability in &request.required_capabilities {
        if !capabilities.contains(capability) {
            return Err(if capability.starts_with("tool:") {
                RejectReason::MissingToolchain
            } else {
                RejectReason::MissingCapability
            });
        }
    }
    if request.required_vendors.iter().any(|vendor| {
        !quotas.iter().any(|quota| {
            quota.vendor == *vendor
                && !quota.rate_limited
                && quota.remaining_ratio.is_finite()
                && quota.remaining_ratio > 0.0
        })
    }) {
        return Err(RejectReason::QuotaExhausted);
    }
    let binding = crate::bundle::ArtifactBinding {
        digest: request.workflow_sha256.clone(),
        peer: peer.to_owned(),
        epoch: request.epoch,
        topic: request.topic_id.clone(),
        task: request.task_id.clone(),
        attempt: request.attempt_id,
    };
    if !cache.published_binding_matches(&binding) {
        return Err(RejectReason::BundleNotStaged);
    }
    Ok(())
}

/// Transport used to deliver durable Sub messages after the session is ready.
/// Result delivery must include all referenced artifacts before returning its acknowledgement.
pub trait SubOutboxTransport: Send + Sync {
    /// Deliver an escalation and return only after the Main acknowledges it.
    fn escalate<'a>(
        &'a self,
        entry: &'a crate::outbox::Entry,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::EscalateResult>>;
    /// Deliver a result and its artifacts, returning the Main's commit acknowledgement.
    fn result<'a>(
        &'a self,
        entry: &'a crate::outbox::Entry,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::ResultAck>>;
}

/// Flush a bounded batch of due Sub messages, retaining failed deliveries.
/// Invoke only while the authenticated session remains Ready. A later invocation
/// retries entries after their recorded backoff. Main-only operations are never sent.
pub async fn flush_sub_outbox(
    outbox: &mut crate::outbox::Outbox,
    transport: &dyn SubOutboxTransport,
    target: &str,
    now_ms: i64,
    limit: usize,
) -> Result<usize, SqlitexError> {
    use crate::outbox::OutboxOp;
    let mut acknowledged = 0;
    outbox.promote_results(target)?;
    for entry in outbox.due(target, now_ms, limit)? {
        let delivered = match entry.key.op {
            OutboxOp::DroneEscalate => transport.escalate(&entry).await.is_ok(),
            OutboxOp::DroneResult => transport.result(&entry).await.is_ok(),
            OutboxOp::DroneCancel | OutboxOp::DroneAnswer => continue,
        };
        if delivered {
            if outbox.ack(&entry.key)? {
                acknowledged += 1;
            }
        } else {
            outbox.record_retry(&entry.key, now_ms)?;
        }
    }
    Ok(acknowledged)
}

/// Launch an already admitted, fully validated plan. Terminal state remains
/// reserved until the caller durably commits the output and result message.
pub async fn launch_admitted(
    store: &mut SubTaskStore,
    launcher: &dyn noko_orchestrator::launcher::DroneLauncher,
    task: &str,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    sink: noko_orchestrator::launcher::DroneEventSink,
    cancellation: tokio_util::sync::CancellationToken,
) -> Result<
    Result<noko_orchestrator::launcher::LaunchOutcome, noko_orchestrator::launcher::LaunchError>,
    SqlitexError,
> {
    let task_id: crate::ids::MeshTaskId =
        task.parse().map_err(|_| rusqlite::Error::InvalidQuery)?;
    let attempt = u64::from(plan.attempt);
    if task_id.drone != plan.drone_id || !store.start(task, attempt)? {
        return Err(rusqlite::Error::InvalidQuery.into());
    }
    Ok(launcher.launch(plan, sink, cancellation).await)
}

/// Request cancellation, waiting for the caller's teardown confirmation.
/// The clock callback supplies the time only after a queued cancellation or a
/// confirmed teardown. The caller must signal teardown only after the launcher
/// has actually stopped.
pub async fn cancel_with_teardown<F, C>(
    store: &mut SubTaskStore,
    task: &str,
    attempt: u64,
    cancellation: &tokio_util::sync::CancellationToken,
    teardown: F,
    now_ms: C,
) -> Result<crate::rpc::CancelResult, SqlitexError>
where
    F: std::future::Future<Output = ()>,
    C: Fn() -> u64,
{
    use crate::rpc::CancelResult;
    match store.cancel(task, attempt, false, now_ms())? {
        CancelResult::CancelPending => {
            cancellation.cancel();
            if tokio::time::timeout(std::time::Duration::from_secs(25), teardown)
                .await
                .is_ok()
            {
                store.cancel(task, attempt, true, now_ms())
            } else {
                Ok(CancelResult::CancelPending)
            }
        }
        other => Ok(other),
    }
}

/// Optional best-effort progress channel. Failure is ignored during execution.
pub trait SubProgress: Send + Sync {
    fn notify<'a>(
        &'a self,
        progress: crate::rpc::ProgressNotification,
    ) -> crate::identity::BoxFuture<'a, io::Result<()>>;
}

/// Authenticated routing and redaction context for one delegated attempt.
pub struct SubSignalContext<'a> {
    pub task: &'a str,
    pub attempt: u64,
    pub target: &'a str,
    pub epoch: u64,
    pub now_ms: i64,
    pub outbox_capacity: usize,
    pub wait_user_timeout_ms: u64,
    pub redactor: &'a noko_redact::Redactor,
    pub progress: Option<&'a dyn SubProgress>,
}

/// Handle a launcher signal. Escalations are persisted and redacted; progress
/// is best effort and never enters the durable queue.
pub async fn handle_sub_signal(
    store: &mut SubTaskStore,
    ctx: &SubSignalContext<'_>,
    signal: noko_orchestrator::launcher::DroneSignal,
) -> Result<(), io::Error> {
    use noko_orchestrator::launcher::DroneSignal;
    match signal {
        DroneSignal::Event(_) => {}
        DroneSignal::Progress {
            seq,
            step,
            elapsed_ms,
        } => {
            if let Some(progress) = ctx.progress {
                let payload = ctx
                    .redactor
                    .redact_json(&serde_json::json!({"step": step, "elapsed_ms": elapsed_ms}));
                let _ = progress
                    .notify(crate::rpc::ProgressNotification {
                        task_id: ctx.task.into(),
                        attempt_id: ctx.attempt,
                        seq,
                        status: "running".into(),
                        payload,
                        epoch: ctx.epoch,
                    })
                    .await;
            }
        }
        DroneSignal::Escalation { request_id, kind } => {
            let mut kind = ctx
                .redactor
                .redact_json(&serde_json::to_value(kind).map_err(io::Error::other)?);
            kind.sort_all_objects();
            let request = crate::rpc::EscalateParams {
                task_id: ctx.task.into(),
                attempt_id: ctx.attempt,
                request_id: request_id.to_string(),
                kind,
                epoch: ctx.epoch,
            };
            let entry = crate::outbox::Entry::new(
                crate::outbox::OutboxKey {
                    target_env: ctx.target.into(),
                    task_id: ctx.task.into(),
                    attempt_id: ctx.attempt.to_string(),
                    op: crate::outbox::OutboxOp::DroneEscalate,
                    request_id: request_id.to_string(),
                },
                serde_json::to_string(&request).map_err(io::Error::other)?,
                ctx.now_ms,
            );
            match store
                .stage_escalation_until(
                    &entry,
                    ctx.outbox_capacity,
                    Some(ctx.now_ms.saturating_add(
                        i64::try_from(ctx.wait_user_timeout_ms).unwrap_or(i64::MAX),
                    )),
                )
                .map_err(io::Error::other)?
            {
                crate::outbox::EnqueueOutcome::Enqueued
                | crate::outbox::EnqueueOutcome::Duplicate => {}
                crate::outbox::EnqueueOutcome::Full => {
                    return Err(io::Error::other("escalation outbox full"));
                }
            }
        }
    }
    Ok(())
}

/// Routing and capacity for a committed result.
pub struct SubResultContext<'a> {
    pub task: &'a str,
    pub target: &'a str,
    pub epoch: u64,
    pub now_ms: i64,
    pub outbox_capacity: usize,
}

/// Commit launcher output locally, then queue its receipt and release the slot.
/// If queueing fails, retry with the same outcome; OutputStore deduplicates by
/// drone and attempt. The workspace patch, when present, must already be durable.
pub fn commit_launch_result(
    store: &mut SubTaskStore,
    outputs: &mut noko_orchestrator::output_ref::OutputStore,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    outcome: &noko_orchestrator::launcher::LaunchOutcome,
    patch: Option<ArtifactHeader>,
    ctx: &SubResultContext<'_>,
) -> io::Result<crate::outbox::EnqueueOutcome> {
    use noko_orchestrator::{
        ids::OutputRefId, output_ref::AllowedTopics, receipt::DroneCompletionReceipt,
    };
    let task_id: crate::ids::MeshTaskId = ctx.task.parse().map_err(io::Error::other)?;
    if task_id.drone != plan.drone_id {
        return Err(io::Error::other("result identity mismatch"));
    }
    let attempt = u64::from(plan.attempt);
    let receipt = DroneCompletionReceipt {
        drone_id: plan.drone_id,
        topic: plan.topic.clone(),
        status: outcome.terminal,
        exit_code: outcome.exit_code,
        steps_completed: outcome.steps_completed,
        artifact_count: u32::try_from(outcome.artifacts.len()).map_err(io::Error::other)?,
        output_ref: OutputRefId::try_from(uuid::Uuid::nil()).map_err(io::Error::other)?,
    };
    let output_ref = outputs
        .commit_default(
            plan.drone_id,
            plan.attempt,
            &plan.topic,
            &outcome.output.media_type,
            std::fs::File::open(&outcome.output.path)?,
            receipt,
        )
        .map_err(io::Error::other)?;
    let output = outputs
        .resolve_authorized(&AllowedTopics::Only(vec![plan.topic.clone()]), output_ref)
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("committed output missing"))?;
    let params = crate::rpc::ResultParams {
        task_id: ctx.task.into(),
        attempt_id: attempt,
        receipt: crate::rpc::DelegatedReceipt {
            status: format!("{:?}", outcome.terminal),
            exit_code: outcome.exit_code,
            steps_completed: outcome.steps_completed.into(),
            artifact_count: u64::try_from(outcome.artifacts.len()).map_err(io::Error::other)?,
        },
        output: ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: ctx.task.into(),
            attempt_id: attempt,
            sha256: output.sha256,
            byte_len: output.byte_len,
            media_type: output.media_type,
        },
        patch,
        epoch: ctx.epoch,
    };
    let entry = crate::outbox::Entry::new(
        crate::outbox::OutboxKey {
            target_env: ctx.target.into(),
            task_id: ctx.task.into(),
            attempt_id: attempt.to_string(),
            op: crate::outbox::OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&params).map_err(io::Error::other)?,
        ctx.now_ms,
    );
    store
        .stage_result(&entry, ctx.outbox_capacity)
        .map_err(io::Error::other)
}

/// Dependencies for supervising one already-admitted attempt. The caller owns
/// this future and is responsible for keeping it alive through teardown.
pub struct SubSupervisorContext<'a> {
    pub store: &'a tokio::sync::Mutex<SubTaskStore>,
    pub outputs: &'a tokio::sync::Mutex<noko_orchestrator::output_ref::OutputStore>,
    pub launcher: &'a dyn noko_orchestrator::launcher::DroneLauncher,
    pub workspace: &'a dyn WorkspaceImporter,
    pub task: &'a str,
    pub target: &'a str,
    pub epoch: u64,
    pub wait_user_timeout_ms: u64,
    pub outbox_capacity: usize,
    pub redactor: &'a noko_redact::Redactor,
    pub progress: Option<&'a dyn SubProgress>,
}

fn current_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

/// Execute a validated plan, persist escalation signals and commit the terminal
/// output. A claimed wait timeout cancels the launcher and commits an empty
/// failure output only after its future returns. The caller owns recovery and
/// must retain this future for the lifetime of the attempt.
pub async fn supervise_admitted(
    ctx: &SubSupervisorContext<'_>,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    cancellation: tokio_util::sync::CancellationToken,
) -> io::Result<()> {
    use noko_orchestrator::launcher::{DroneEventSink, DroneSignal};
    let task: crate::ids::MeshTaskId = ctx.task.parse().map_err(io::Error::other)?;
    let attempt = u64::from(plan.attempt);
    if task.drone != plan.drone_id
        || !ctx
            .store
            .lock()
            .await
            .start(ctx.task, attempt)
            .map_err(io::Error::other)?
    {
        return Err(io::Error::other("attempt was not admitted"));
    }
    let (sink, mut signals) = DroneEventSink::channel();
    let launch = ctx.launcher.launch(plan, sink, cancellation.clone());
    tokio::pin!(launch);
    let mut timer = tokio::time::interval(std::time::Duration::from_millis(100));
    let mut expired = false;
    let mut signals_open = true;
    let mut signal_error: Option<io::Error> = None;
    let outcome = loop {
        tokio::select! {
            result = &mut launch => break result,
            signal = signals.recv(), if signals_open => if let Some(signal) = signal {
                let context = SubSignalContext { task: ctx.task, attempt, target: ctx.target, epoch: ctx.epoch, now_ms: current_ms(), outbox_capacity: ctx.outbox_capacity, wait_user_timeout_ms: ctx.wait_user_timeout_ms, redactor: ctx.redactor, progress: ctx.progress };
                if matches!(signal, DroneSignal::Progress { .. }) {
                    // Progress can be dropped if delivery stalls or the peer is offline.
                    let _ = tokio::time::timeout(std::time::Duration::from_millis(100), async { handle_sub_signal(&mut *ctx.store.lock().await, &context, signal).await }).await;
                } else if let Err(error) = handle_sub_signal(&mut *ctx.store.lock().await, &context, signal).await {
                    signal_error = Some(error); cancellation.cancel();
                }
            } else {
                signals_open = false;
            },
            _ = timer.tick(), if !expired => {
                if ctx.store.lock().await.claim_expired_wait(ctx.task, attempt, current_ms()).map_err(io::Error::other)? {
                    expired = true; cancellation.cancel();
                }
            }
        }
    };
    // Drain anything emitted immediately before completion.
    while let Ok(signal) = signals.try_recv() {
        let context = SubSignalContext {
            task: ctx.task,
            attempt,
            target: ctx.target,
            epoch: ctx.epoch,
            now_ms: current_ms(),
            outbox_capacity: ctx.outbox_capacity,
            wait_user_timeout_ms: ctx.wait_user_timeout_ms,
            redactor: ctx.redactor,
            progress: ctx.progress,
        };
        handle_sub_signal(&mut *ctx.store.lock().await, &context, signal).await?;
    }
    let result_ctx = SubResultContext {
        task: ctx.task,
        target: ctx.target,
        epoch: ctx.epoch,
        now_ms: current_ms(),
        outbox_capacity: ctx.outbox_capacity,
    };
    let mut store = ctx.store.lock().await;
    let mut outputs = ctx.outputs.lock().await;
    let queued = match outcome {
        Ok(outcome) if !expired && signal_error.is_none() => {
            let patch = match &plan.workspace {
                noko_orchestrator::caps::WorkspaceSnapshot::Local { root }
                | noko_orchestrator::caps::WorkspaceSnapshot::Worktree { path: root, .. } => {
                    ctx.workspace.result_patch(ctx.task, attempt, root).await?
                }
                _ => None,
            };
            commit_launch_result(&mut store, &mut outputs, plan, &outcome, patch, &result_ctx)?
        }
        _ => commit_empty_result(
            &mut store,
            &mut outputs,
            plan,
            &result_ctx,
            if expired {
                "WaitUserTimeout"
            } else if signal_error.is_some() {
                "FailedError"
            } else if cancellation.is_cancelled() {
                "Cancelled"
            } else {
                "FailedError"
            },
        )?,
    };
    if queued == crate::outbox::EnqueueOutcome::Full {
        return Err(io::Error::other("result outbox full"));
    }
    Ok(())
}

fn commit_empty_result(
    store: &mut SubTaskStore,
    outputs: &mut noko_orchestrator::output_ref::OutputStore,
    plan: &noko_orchestrator::caps::ResolvedLaunchPlan,
    ctx: &SubResultContext<'_>,
    status: &str,
) -> io::Result<crate::outbox::EnqueueOutcome> {
    use noko_orchestrator::{
        ids::OutputRefId,
        output_ref::AllowedTopics,
        receipt::{DroneCompletionReceipt, DroneTerminalStatus},
    };
    let terminal = if status == "Cancelled" {
        DroneTerminalStatus::Cancelled
    } else {
        DroneTerminalStatus::FailedError
    };
    let receipt = DroneCompletionReceipt {
        drone_id: plan.drone_id,
        topic: plan.topic.clone(),
        status: terminal,
        exit_code: None,
        steps_completed: 0,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::nil()).map_err(io::Error::other)?,
    };
    let output_ref = outputs
        .commit_default(
            plan.drone_id,
            plan.attempt,
            &plan.topic,
            "application/octet-stream",
            &[][..],
            receipt,
        )
        .map_err(io::Error::other)?;
    let output = outputs
        .resolve_authorized(&AllowedTopics::Only(vec![plan.topic.clone()]), output_ref)
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other("committed output missing"))?;
    let attempt = u64::from(plan.attempt);
    let params = crate::rpc::ResultParams {
        task_id: ctx.task.into(),
        attempt_id: attempt,
        receipt: crate::rpc::DelegatedReceipt {
            status: status.into(),
            exit_code: None,
            steps_completed: 0,
            artifact_count: 0,
        },
        output: ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: ctx.task.into(),
            attempt_id: attempt,
            sha256: output.sha256,
            byte_len: output.byte_len,
            media_type: output.media_type,
        },
        patch: None,
        epoch: ctx.epoch,
    };
    let entry = crate::outbox::Entry::new(
        crate::outbox::OutboxKey {
            target_env: ctx.target.into(),
            task_id: ctx.task.into(),
            attempt_id: attempt.to_string(),
            op: crate::outbox::OutboxOp::DroneResult,
            request_id: String::new(),
        },
        serde_json::to_string(&params).map_err(io::Error::other)?,
        ctx.now_ms,
    );
    store
        .stage_result(&entry, ctx.outbox_capacity)
        .map_err(io::Error::other)
}
