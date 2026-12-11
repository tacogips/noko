//! Persistent Main-side delegation fence and workspace export contract.

#[path = "delegate_main_health.rs"]
mod health;
pub use health::*;

use std::{io, path::PathBuf};

use noko_orchestrator::caps::{ResolvedLaunchPlan, WorkspaceSnapshot};
use noko_sqlitex::{Database, SqlitexError};
use rusqlite::{OptionalExtension, TransactionBehavior, params};

use crate::rpc::{WorkspaceMode, WorkspaceSpec};

pub(crate) const MIGRATION_SQL: &str = "
CREATE TABLE IF NOT EXISTS main_fences (
 task_id TEXT PRIMARY KEY, next_attempt_id INTEGER NOT NULL,
 phase TEXT NOT NULL, node TEXT, attempt_id INTEGER
);
CREATE TABLE IF NOT EXISTS main_node_health (
 node TEXT PRIMARY KEY, disconnected_at INTEGER NOT NULL, grace_emitted INTEGER NOT NULL,
 connected INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS main_node_escalations (
 node TEXT NOT NULL, task_id TEXT NOT NULL, attempt_id INTEGER NOT NULL,
 PRIMARY KEY(node, task_id, attempt_id)
);";

/// Exported workspace material to stage on a remote node.
pub struct WorkspaceArtifacts {
    pub spec: WorkspaceSpec,
    pub bundle_path: Option<PathBuf>,
    pub patch_path: Option<PathBuf>,
}

/// Workspace operations supplied by the composition layer.
pub trait WorkspaceExporter: Send + Sync {
    fn export<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
    ) -> crate::identity::BoxFuture<'a, io::Result<WorkspaceArtifacts>>;
    /// Stage a verified result artifact for import.
    fn stage_result(&self, _bytes: &[u8]) -> io::Result<PathBuf> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "result staging unavailable",
        ))
    }
    fn import_result<'a>(
        &'a self,
        task: &'a str,
        patch_artifact: &'a std::path::Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<()>>;
}

/// Workspace implementation that accepts only tasks without a workspace.
pub struct NoWorkspace;
impl WorkspaceExporter for NoWorkspace {
    fn export<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
    ) -> crate::identity::BoxFuture<'a, io::Result<WorkspaceArtifacts>> {
        Box::pin(async move {
            if !matches!(plan.workspace, WorkspaceSnapshot::None) {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    "workspace unavailable",
                ));
            }
            Ok(WorkspaceArtifacts {
                spec: WorkspaceSpec {
                    mode: WorkspaceMode::None,
                    base_commit: None,
                    has_patch: false,
                },
                bundle_path: None,
                patch_path: None,
            })
        })
    }
    fn import_result<'a>(
        &'a self,
        _task: &'a str,
        _patch_artifact: &'a std::path::Path,
    ) -> crate::identity::BoxFuture<'a, io::Result<()>> {
        Box::pin(async {
            Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "workspace unavailable",
            ))
        })
    }
}

/// Persisted phase of a single executor fence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MainFencePhase {
    Unplaced,
    PendingAck(String, u64),
    Active(String, u64),
    Cancelling(String, u64),
    Terminal(String, u64),
}
/// Persisted attempt counter and executor state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MainFenceState {
    pub next_attempt_id: u64,
    pub phase: MainFencePhase,
}
/// Inputs to the Lean Main fence transition.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MainFenceEvent {
    DispatchTo(String),
    AckAccepted(String, u64),
    AckRejected(String, u64),
    AckTimeout,
    RequestCancel,
    AckCancelled(String, u64),
    Complete(String, u64),
}
impl Default for MainFenceState {
    fn default() -> Self {
        Self {
            next_attempt_id: 1,
            phase: MainFencePhase::Unplaced,
        }
    }
}

/// SQLite-backed fence. Dispatch must be committed before any network send.
pub struct MainFenceStore {
    db: Database,
}
impl MainFenceStore {
    pub fn new(mut db: Database) -> Result<Self, SqlitexError> {
        db.with_transaction(TransactionBehavior::Immediate, |tx| {
            tx.connection().execute_batch(MIGRATION_SQL)?;
            tx.connection()
                .execute_batch(crate::scheduler::MIGRATION_SQL)?;
            tx.connection()
                .execute_batch(crate::outbox::MIGRATION_SQL)?;
            Ok::<_, SqlitexError>(())
        })?;
        Ok(Self { db })
    }
    pub fn get(&self, task: &str) -> Result<MainFenceState, SqlitexError> {
        read_fence(self.db.connection(), task)
    }
    /// Apply one transition under an immediate transaction, ignoring stale acknowledgements.
    pub fn transition(
        &mut self,
        task: &str,
        event: MainFenceEvent,
    ) -> Result<MainFenceState, SqlitexError> {
        self.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let connection = tx.connection();
            let mut state = read_fence(connection, task)?;
            let release = match (&state.phase, &event) {
                (MainFencePhase::Cancelling(node, attempt), MainFenceEvent::AckCancelled(ack_node, ack_attempt))
                    if node == ack_node && attempt == ack_attempt => Some(node.clone()),
                _ => None,
            };
            step_fence(&mut state, event)?;
            if let Some(node) = release {
                connection.execute("DELETE FROM reservations WHERE env=?1 AND drone=?2", params![node, task])?;
            }
            let (phase, node, attempt) = match &state.phase {
                MainFencePhase::Unplaced => ("unplaced", None, None),
                MainFencePhase::PendingAck(n, a) => ("pending_ack", Some(n), Some(*a)),
                MainFencePhase::Active(n, a) => ("active", Some(n), Some(*a)),
                MainFencePhase::Cancelling(n, a) => ("cancelling", Some(n), Some(*a)),
                MainFencePhase::Terminal(n, a) => ("terminal", Some(n), Some(*a)),
            };
            let next = i64::try_from(state.next_attempt_id).map_err(|_| rusqlite::Error::InvalidQuery)?;
            let attempt = attempt.map(i64::try_from).transpose().map_err(|_| rusqlite::Error::InvalidQuery)?;
            connection.execute("INSERT INTO main_fences VALUES (?1,?2,?3,?4,?5) ON CONFLICT(task_id) DO UPDATE SET next_attempt_id=excluded.next_attempt_id, phase=excluded.phase, node=excluded.node, attempt_id=excluded.attempt_id", params![task,next,phase,node,attempt])?;
            Ok(state)
        })
    }
}
fn step_fence(state: &mut MainFenceState, event: MainFenceEvent) -> Result<(), SqlitexError> {
    match (&state.phase, event) {
        (MainFencePhase::Unplaced, MainFenceEvent::DispatchTo(node)) => {
            let attempt = state.next_attempt_id;
            state.next_attempt_id = attempt
                .checked_add(1)
                .ok_or(rusqlite::Error::InvalidQuery)?;
            state.phase = MainFencePhase::PendingAck(node, attempt);
        }
        (MainFencePhase::PendingAck(node, attempt), MainFenceEvent::AckAccepted(n, a))
            if *node == n && *attempt == a =>
        {
            state.phase = MainFencePhase::Active(n, a)
        }
        (MainFencePhase::PendingAck(node, attempt), MainFenceEvent::AckRejected(n, a))
            if *node == n && *attempt == a =>
        {
            state.phase = MainFencePhase::Unplaced
        }
        (
            MainFencePhase::PendingAck(node, attempt) | MainFencePhase::Active(node, attempt),
            MainFenceEvent::RequestCancel,
        ) => state.phase = MainFencePhase::Cancelling(node.clone(), *attempt),
        (MainFencePhase::Cancelling(node, attempt), MainFenceEvent::AckCancelled(n, a))
            if *node == n && *attempt == a =>
        {
            state.phase = MainFencePhase::Unplaced
        }
        (
            MainFencePhase::PendingAck(node, attempt)
            | MainFencePhase::Active(node, attempt)
            | MainFencePhase::Cancelling(node, attempt),
            MainFenceEvent::Complete(n, a),
        ) if *node == n && *attempt == a => state.phase = MainFencePhase::Terminal(n, a),
        _ => {}
    }
    Ok(())
}
fn read_fence(
    connection: &rusqlite::Connection,
    task: &str,
) -> Result<MainFenceState, SqlitexError> {
    let row: Option<(i64, String, Option<String>, Option<i64>)> = connection
        .query_row(
            "SELECT next_attempt_id,phase,node,attempt_id FROM main_fences WHERE task_id=?1",
            [task],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?;
    let Some((next, phase, node, attempt)) = row else {
        return Ok(MainFenceState::default());
    };
    let next_attempt_id = u64::try_from(next).map_err(|_| rusqlite::Error::InvalidQuery)?;
    let phase = if phase == "unplaced" && node.is_none() && attempt.is_none() {
        MainFencePhase::Unplaced
    } else {
        let node = node.ok_or(rusqlite::Error::InvalidQuery)?;
        let attempt = u64::try_from(attempt.ok_or(rusqlite::Error::InvalidQuery)?)
            .map_err(|_| rusqlite::Error::InvalidQuery)?;
        match phase.as_str() {
            "pending_ack" => MainFencePhase::PendingAck(node, attempt),
            "active" => MainFencePhase::Active(node, attempt),
            "cancelling" => MainFencePhase::Cancelling(node, attempt),
            "terminal" => MainFencePhase::Terminal(node, attempt),
            _ => return Err(rusqlite::Error::InvalidQuery.into()),
        }
    };
    Ok(MainFenceState {
        next_attempt_id,
        phase,
    })
}

/// Transport for delivering persisted Main-side control operations.
pub trait MainOutboxTransport: Send + Sync {
    fn cancel<'a>(
        &'a self,
        entry: &'a crate::outbox::Entry,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::CancelResult>>;
    fn answer<'a>(
        &'a self,
        entry: &'a crate::outbox::Entry,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::AnswerResult>>;
}

/// Flush due control messages, preserving pending and failed deliveries for retry.
/// Cancellation is acknowledged only after the matching fence has transitioned.
pub async fn flush_main_outbox(
    outbox: &mut crate::outbox::Outbox,
    fences: &mut MainFenceStore,
    transport: &dyn MainOutboxTransport,
    target: &str,
    now_ms: i64,
    limit: usize,
) -> Result<usize, SqlitexError> {
    use crate::{
        outbox::OutboxOp,
        rpc::{AnswerResult, CancelResult},
    };
    let mut acknowledged = 0;
    for entry in outbox.due(target, now_ms, limit)? {
        let delivered = match entry.key.op {
            OutboxOp::DroneCancel => match transport.cancel(&entry).await {
                Ok(CancelResult::AlreadyTerminal) => true,
                Ok(CancelResult::CancelAck { .. }) => {
                    if let Ok(attempt) = entry.key.attempt_id.parse::<u64>() {
                        let previous = fences.get(&entry.key.task_id)?;
                        if previous.phase == MainFencePhase::Cancelling(target.to_owned(), attempt)
                        {
                            fences.transition(
                                &entry.key.task_id,
                                MainFenceEvent::AckCancelled(target.to_owned(), attempt),
                            )?;
                            true
                        } else {
                            !matches!(previous.phase, MainFencePhase::PendingAck(ref node, id) | MainFencePhase::Active(ref node, id) | MainFencePhase::Cancelling(ref node, id) if node == target && id == attempt)
                        }
                    } else {
                        false
                    }
                }
                _ => false,
            },
            OutboxOp::DroneAnswer => matches!(
                transport.answer(&entry).await,
                Ok(AnswerResult::Resolved | AnswerResult::AlreadyResolved)
            ),
            OutboxOp::DroneEscalate | OutboxOp::DroneResult => continue,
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

/// Authenticate a Sub-origin message and bind its epoch to the message body.
pub fn check_sub_ingress(
    ingress: &crate::ingress::MeshIngress,
    method: crate::rpc::WireMethod,
    epoch: u64,
) -> Result<(), crate::ingress::IngressRejection> {
    use crate::{ingress::IngressRejection, rpc::WireMethod};
    if !matches!(
        method,
        WireMethod::DroneProgress | WireMethod::DroneEscalate | WireMethod::DroneResult
    ) || ingress.method != method
        || ingress.msg_epoch != epoch
    {
        return Err(IngressRejection::RoleForbidden);
    }
    crate::ingress::check_mesh_v2_ingress(ingress)
}

/// Verify a fully received artifact before any output is committed.
pub fn verify_result_artifact(
    header: &crate::framing::ArtifactHeader,
    task: &str,
    attempt: u64,
    bytes: &[u8],
) -> io::Result<()> {
    use crate::framing::ArtifactPurpose;
    if header.purpose != ArtifactPurpose::Output
        || header.task_id != task
        || header.attempt_id != attempt
        || u64::try_from(bytes.len()).ok() != Some(header.byte_len)
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "artifact identity mismatch",
        ));
    }
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let actual = digest
        .as_ref()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    if actual != header.sha256 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "artifact digest mismatch",
        ));
    }
    Ok(())
}

/// A ready, authenticated Sub session. Implementations stage the bundle before sending.
pub trait MainSession: Send + Sync {
    /// Query an admitted attempt over the authenticated session.
    fn query_attempt<'a>(
        &'a self,
        _task: &'a str,
        _attempt: u64,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::QueryAttemptResult>> {
        Box::pin(async {
            Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "attempt query unsupported",
            ))
        })
    }
    fn delegate<'a>(
        &'a self,
        task: &'a str,
        plan: &'a ResolvedLaunchPlan,
        workspace: &'a WorkspaceArtifacts,
    ) -> crate::identity::BoxFuture<'a, io::Result<crate::rpc::DelegateAck>>;
}

/// Durable result and post-commit reservation cleanup outcome.
#[derive(Debug)]
pub struct CommitOutcome {
    /// Result acknowledgement after checking the durable fence.
    pub ack: crate::rpc::ResultAck,
    /// Whether this invocation transitioned the fence to terminal.
    pub committed_now: bool,
    /// Failure to release the reservation after checking the fence.
    pub release_error: Option<noko_orchestrator::launcher::RemoteError>,
}

/// Main-side executor using a persisted fence and authenticated sessions.
pub struct MainDelegator {
    origin: crate::ids::EnvId,
    fences: std::sync::Mutex<MainFenceStore>,
    scheduler: std::sync::Arc<crate::scheduler::MeshScheduler>,
    sessions: std::sync::Mutex<std::collections::BTreeMap<String, std::sync::Arc<dyn MainSession>>>,
    workspace: std::sync::Arc<dyn WorkspaceExporter>,
    result_lock: tokio::sync::Mutex<()>,
}
impl MainDelegator {
    pub fn new(
        origin: crate::ids::EnvId,
        fences: MainFenceStore,
        scheduler: std::sync::Arc<crate::scheduler::MeshScheduler>,
        workspace: std::sync::Arc<dyn WorkspaceExporter>,
    ) -> Self {
        Self {
            origin,
            fences: std::sync::Mutex::new(fences),
            scheduler,
            sessions: std::sync::Mutex::new(std::collections::BTreeMap::new()),
            workspace,
            result_lock: tokio::sync::Mutex::new(()),
        }
    }
    /// Register a session after authentication and readiness have been checked.
    pub fn set_session(
        &self,
        node: String,
        session: std::sync::Arc<dyn MainSession>,
    ) -> Result<(), noko_orchestrator::launcher::RemoteError> {
        self.sessions
            .lock()
            .map_err(|_| remote_error("session registry unavailable"))?
            .insert(node, session);
        Ok(())
    }
    pub fn remove_session(
        &self,
        node: &str,
    ) -> Result<(), noko_orchestrator::launcher::RemoteError> {
        self.sessions
            .lock()
            .map_err(|_| remote_error("session registry unavailable"))?
            .remove(node);
        Ok(())
    }
    /// Stage an authenticated result artifact for the workspace importer.
    pub fn stage_result_patch(&self, bytes: &[u8]) -> io::Result<PathBuf> {
        self.workspace.stage_result(bytes)
    }
    /// Commit a verified result under the cross-process fence lock.
    #[allow(clippy::too_many_arguments)]
    pub async fn commit_result(
        &self,
        session: &InboundSession<'_>,
        epoch: u64,
        patch: Option<&std::path::Path>,
        header: &crate::framing::ArtifactHeader,
        bytes: &[u8],
        topic: &noko_tasks::TopicId,
        receipt: noko_orchestrator::receipt::DroneCompletionReceipt,
        outputs: &mut noko_orchestrator::output_ref::OutputStore,
    ) -> Result<crate::rpc::ResultAck, noko_orchestrator::launcher::RemoteError> {
        let outcome = self
            .commit_result_detailed(
                session, epoch, patch, header, bytes, topic, receipt, outputs,
            )
            .await?;
        match outcome.release_error {
            Some(error) => Err(error),
            None => Ok(outcome.ack),
        }
    }

    /// Commit a result and report durable completion independently of reservation cleanup.
    #[allow(clippy::too_many_arguments)]
    pub async fn commit_result_detailed(
        &self,
        session: &InboundSession<'_>,
        epoch: u64,
        patch: Option<&std::path::Path>,
        header: &crate::framing::ArtifactHeader,
        bytes: &[u8],
        topic: &noko_tasks::TopicId,
        receipt: noko_orchestrator::receipt::DroneCompletionReceipt,
        outputs: &mut noko_orchestrator::output_ref::OutputStore,
    ) -> Result<CommitOutcome, noko_orchestrator::launcher::RemoteError> {
        let node = session.peer(crate::rpc::WireMethod::DroneResult, epoch)?;
        if receipt.topic != *topic {
            return Err(remote_error("result topic mismatch"));
        }
        let task = self.task(receipt.drone_id);
        verify_result_artifact(header, &task, header.attempt_id, bytes)
            .map_err(|_| remote_error("invalid result artifact"))?;
        let attempt = noko_orchestrator::ids::AttemptId::try_from(header.attempt_id)
            .map_err(|_| remote_error("invalid attempt"))?;
        let _result_guard = self.result_lock.lock().await;
        {
            let fences = self
                .fences
                .lock()
                .map_err(|_| remote_error("fence unavailable"))?;
            let state = fences
                .get(&task)
                .map_err(|_| remote_error("fence unavailable"))?;
            if state.phase == MainFencePhase::Terminal(node.to_owned(), header.attempt_id) {
                drop(fences);
                let release_error = self
                    .scheduler
                    .release(node, &task)
                    .err()
                    .map(|_| remote_error("reservation release failed"));
                return Ok(CommitOutcome {
                    ack: crate::rpc::ResultAck::Duplicate,
                    committed_now: false,
                    release_error,
                });
            }
            if !matches!(&state.phase, MainFencePhase::PendingAck(n, a) | MainFencePhase::Active(n, a) | MainFencePhase::Cancelling(n, a) if n == node && *a == header.attempt_id)
            {
                return Err(remote_error("result fence mismatch"));
            }
        }
        if let Some(path) = patch {
            self.workspace
                .import_result(&task, path)
                .await
                .map_err(|_| remote_error("result patch import failed"))?;
        }
        let mut fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("fence unavailable"))?;
        let result = fences.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let state = read_fence(c, &task)?;
            if state.phase == MainFencePhase::Terminal(node.to_owned(), header.attempt_id) {
                return Ok(crate::rpc::ResultAck::Duplicate);
            }
            if !matches!(&state.phase, MainFencePhase::PendingAck(n, a) | MainFencePhase::Active(n, a) | MainFencePhase::Cancelling(n, a) if n == node && *a == header.attempt_id) {
                return Err(rusqlite::Error::InvalidQuery.into());
            }
            outputs.commit_default(receipt.drone_id, attempt, topic, &header.media_type, bytes, receipt)
                .map_err(|_| rusqlite::Error::InvalidQuery)?;
            c.execute("UPDATE main_fences SET phase='terminal' WHERE task_id=?1", [&task])?;
            Ok::<_, SqlitexError>(crate::rpc::ResultAck::Committed)
        }).map_err(|_| remote_error("result commit failed"))?;
        drop(fences);
        let committed_now = matches!(result, crate::rpc::ResultAck::Committed);
        let release_error = self
            .scheduler
            .release(node, &task)
            .err()
            .map(|_| remote_error("reservation release failed"));
        Ok(CommitOutcome {
            ack: result,
            committed_now,
            release_error,
        })
    }
    fn enqueue_control(
        &self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
        request: &str,
        payload: String,
        cancel: bool,
    ) -> Result<(), noko_orchestrator::launcher::RemoteError> {
        let task = self.task(drone);
        let attempt = u64::from(attempt);
        let mut fences = self
            .fences
            .lock()
            .map_err(|_| remote_error("fence unavailable"))?;
        fences.db.with_transaction(TransactionBehavior::Immediate, |tx| {
            let c = tx.connection();
            let mut state = read_fence(c, &task)?;
            let node = match state.phase.clone() {
                MainFencePhase::PendingAck(node, id) | MainFencePhase::Active(node, id) | MainFencePhase::Cancelling(node, id) if id == attempt => node,
                _ => return Err(rusqlite::Error::InvalidQuery.into()),
            };
            let op = if cancel { "drone_cancel" } else { "drone_answer" };
            let id = attempt.to_string();
            let exists: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5)", params![node, task, id, op, request], |r| r.get(0))?;
            if exists {
                let prior: String = c.query_row("SELECT payload_json FROM outbox WHERE target_env=?1 AND task_id=?2 AND attempt_id=?3 AND op=?4 AND request_id=?5", params![node, task, id, op, request], |r| r.get(0))?;
                if prior != payload { return Err(rusqlite::Error::InvalidQuery.into()); }
            }
            if !exists {
                let count: i64 = c.query_row("SELECT COUNT(*) FROM outbox WHERE target_env=?1", [&node], |r| r.get(0))?;
                if count >= crate::outbox::DEFAULT_MAX_SIZE as i64 { return Err(rusqlite::Error::InvalidQuery.into()); }
                c.execute("INSERT INTO outbox VALUES (?1,?2,?3,?4,?5,?6,0,?7,0,0)", params![node,task,id,op,request,payload,crate::outbox::DEFAULT_MAX_ATTEMPTS])?;
            }
            if cancel {
                step_fence(&mut state, MainFenceEvent::RequestCancel)?;
                if state.phase != MainFencePhase::Cancelling(node.clone(), attempt) { return Err(rusqlite::Error::InvalidQuery.into()); }
                c.execute("UPDATE main_fences SET phase='cancelling' WHERE task_id=?1 AND node=?2 AND attempt_id=?3", params![task, node, i64::try_from(attempt).map_err(|_| rusqlite::Error::InvalidQuery)?])?;
            }
            Ok::<_, SqlitexError>(())
        }).map_err(|_| remote_error("durable control enqueue failed"))
    }
    /// Place and dispatch up to three confirmed attempts. An uncertain send never spills over.
    pub async fn place_and_delegate(
        &self,
        request: &noko_orchestrator::launcher::PlacementRequest,
        plan: &ResolvedLaunchPlan,
        now_ms: i64,
    ) -> Result<(String, ResolvedLaunchPlan), noko_orchestrator::launcher::RemoteError> {
        use noko_orchestrator::launcher::{PlacementDecision, RemoteDroneExecutor};
        let mut request = request.clone();
        let task = self.task(plan.drone_id);
        for _ in 0..3 {
            let attempt = {
                let fences = self
                    .fences
                    .lock()
                    .map_err(|_| remote_error("fence unavailable"))?;
                let state = fences
                    .get(&task)
                    .map_err(|_| remote_error("fence read failed"))?;
                if state.phase != MainFencePhase::Unplaced {
                    return Err(remote_error("cannot place while an attempt is in flight"));
                }
                state.next_attempt_id
            };
            let node = match self
                .scheduler
                .select_and_reserve_at(&request, &task, now_ms)
                .map_err(|_| remote_error("placement failed"))?
            {
                PlacementDecision::Remote(node) => node,
                _ => return Err(remote_error("NoEligibleNode")),
            };
            let mut next = plan.clone();
            next.attempt = noko_orchestrator::ids::AttemptId::try_from(attempt)
                .map_err(|_| remote_error("invalid attempt"))?;
            if self.delegate(&next, &node).await?.accepted {
                return Ok((node, next));
            }
            request.exclude.push(node);
        }
        Err(remote_error("NoEligibleNode"))
    }
    fn task(&self, drone: noko_orchestrator::ids::DroneId) -> String {
        crate::ids::MeshTaskId {
            origin: self.origin.clone(),
            drone,
        }
        .to_string()
    }
}
fn remote_error(message: &str) -> noko_orchestrator::launcher::RemoteError {
    noko_orchestrator::launcher::RemoteError(message.to_owned())
}
impl noko_orchestrator::launcher::PlacementPort for MainDelegator {
    fn place(
        &self,
        request: &noko_orchestrator::launcher::PlacementRequest,
    ) -> noko_orchestrator::launcher::PlacementDecision {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis();
        self.scheduler
            .select_and_reserve_at(
                request,
                &self.task(request.drone_id),
                i64::try_from(now).unwrap_or(i64::MAX),
            )
            .unwrap_or_else(|_| {
                noko_orchestrator::launcher::PlacementDecision::NoEligibleNode(
                    "no eligible node".into(),
                )
            })
    }
}
impl noko_orchestrator::launcher::RemoteDroneExecutor for MainDelegator {
    fn query_attempt(
        &self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<'_, noko_orchestrator::launcher::DelegateOutcome>
    {
        Box::pin(async move {
            use noko_orchestrator::launcher::DelegateOutcome;
            let task = self.task(drone);
            let id = u64::from(attempt);
            let node = match self
                .fences
                .lock()
                .ok()
                .and_then(|f| f.get(&task).ok())
                .map(|s| s.phase)
            {
                Some(MainFencePhase::Active(_, a) | MainFencePhase::Terminal(_, a)) if a == id => {
                    return DelegateOutcome::Accepted;
                }
                Some(MainFencePhase::PendingAck(node, a)) if a == id => node,
                _ => return DelegateOutcome::Uncertain,
            };
            let session = self
                .sessions
                .lock()
                .ok()
                .and_then(|sessions| sessions.get(&node).cloned());
            let Some(session) = session else {
                return DelegateOutcome::Uncertain;
            };
            let result = match session.query_attempt(&task, id).await {
                Ok(result) => result,
                Err(_) => return DelegateOutcome::Uncertain,
            };
            if result == crate::rpc::QueryAttemptResult::Rejected {
                let Ok(mut fences) = self.fences.lock() else {
                    return DelegateOutcome::Uncertain;
                };
                return match fences.transition(&task, MainFenceEvent::AckRejected(node.clone(), id))
                {
                    Ok(state)
                        if state.phase == MainFencePhase::Unplaced
                            && self.scheduler.release(&node, &task).is_ok() =>
                    {
                        DelegateOutcome::Rejected
                    }
                    _ => DelegateOutcome::Uncertain,
                };
            }
            let Ok(mut fences) = self.fences.lock() else {
                return DelegateOutcome::Uncertain;
            };
            match fences.transition(&task, MainFenceEvent::AckAccepted(node.clone(), id)) {
                Ok(state) if state.phase == MainFencePhase::Active(node, id) => {
                    DelegateOutcome::Accepted
                }
                _ => DelegateOutcome::Uncertain,
            }
        })
    }
    fn delegate<'a>(
        &'a self,
        plan: &'a ResolvedLaunchPlan,
        env: &'a str,
    ) -> noko_orchestrator::launcher::BoxFuture<
        'a,
        Result<noko_orchestrator::launcher::RemoteAck, noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async move {
            use crate::rpc::DelegateAck;
            let task = self.task(plan.drone_id);
            let attempt = u64::from(plan.attempt);
            {
                let mut fences = self
                    .fences
                    .lock()
                    .map_err(|_| remote_error("fence unavailable"))?;
                let state = fences
                    .get(&task)
                    .map_err(|_| remote_error("fence read failed"))?;
                match state.phase {
                    MainFencePhase::Unplaced if state.next_attempt_id == attempt => {
                        let dispatched = fences
                            .transition(&task, MainFenceEvent::DispatchTo(env.to_owned()))
                            .map_err(|_| remote_error("fence write failed"))?;
                        if dispatched.phase != MainFencePhase::PendingAck(env.to_owned(), attempt) {
                            return Err(remote_error("attempt does not match the persisted fence"));
                        }
                    }
                    MainFencePhase::PendingAck(node, id) if node == env && id == attempt => {}
                    MainFencePhase::Active(node, id) if node == env && id == attempt => {
                        return Ok(noko_orchestrator::launcher::RemoteAck { accepted: true });
                    }
                    _ => return Err(remote_error("attempt does not match the persisted fence")),
                }
            }
            let workspace = self
                .workspace
                .export(plan)
                .await
                .map_err(|_| remote_error("workspace export failed"))?;
            // Calling delegate again with this same plan and node resumes a persisted
            // PendingAck after these bounded attempts are exhausted.
            let mut response = None;
            for retry in 0..3 {
                if retry > 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(25 << (retry - 1))).await;
                }
                let state = self
                    .fences
                    .lock()
                    .map_err(|_| remote_error("fence unavailable"))?
                    .get(&task)
                    .map_err(|_| remote_error("fence read failed"))?;
                if state.phase != MainFencePhase::PendingAck(env.to_owned(), attempt) {
                    return Err(remote_error("attempt no longer pending"));
                }
                let session = self
                    .sessions
                    .lock()
                    .map_err(|_| remote_error("session registry unavailable"))?
                    .get(env)
                    .cloned();
                if let Some(session) = session
                    && let Ok(Ok(ack)) = tokio::time::timeout(
                        std::time::Duration::from_secs(5),
                        session.delegate(&task, plan, &workspace),
                    )
                    .await
                {
                    response = Some(ack);
                    break;
                }
            }
            let response = response
                .ok_or_else(|| remote_error("delivery uncertain; acknowledgement pending"))?;
            let mut fences = self
                .fences
                .lock()
                .map_err(|_| remote_error("fence unavailable"))?;
            match response {
                DelegateAck::Accepted | DelegateAck::DuplicateInFlight => {
                    let state = fences
                        .transition(&task, MainFenceEvent::AckAccepted(env.to_owned(), attempt))
                        .map_err(|_| remote_error("fence write failed"))?;
                    if state.phase != MainFencePhase::Active(env.to_owned(), attempt) {
                        return Err(remote_error("stale acknowledgement"));
                    }
                    Ok(noko_orchestrator::launcher::RemoteAck { accepted: true })
                }
                DelegateAck::Rejected(_) => {
                    let state = fences
                        .transition(&task, MainFenceEvent::AckRejected(env.to_owned(), attempt))
                        .map_err(|_| remote_error("fence write failed"))?;
                    if state.phase != MainFencePhase::Unplaced
                        || state.next_attempt_id != attempt.saturating_add(1)
                    {
                        return Err(remote_error("stale acknowledgement"));
                    }
                    self.scheduler
                        .release(env, &task)
                        .map_err(|_| remote_error("reservation release failed"))?;
                    Ok(noko_orchestrator::launcher::RemoteAck { accepted: false })
                }
                DelegateAck::ReplayTerminal { .. } => Err(remote_error(
                    "terminal replay requires result reconciliation",
                )),
            }
        })
    }
    fn cancel_remote(
        &self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async move { self.enqueue_control(drone, attempt, "", "{}".into(), true) })
    }
    fn deliver_answer(
        &self,
        drone: noko_orchestrator::ids::DroneId,
        attempt: noko_orchestrator::ids::AttemptId,
        request_id: noko_orchestrator::ids::EscalationRequestId,
        answer: noko_orchestrator::state::EscalationAnswer,
    ) -> noko_orchestrator::launcher::BoxFuture<
        '_,
        Result<(), noko_orchestrator::launcher::RemoteError>,
    > {
        Box::pin(async move {
            let payload =
                serde_json::to_string(&answer).map_err(|_| remote_error("invalid answer"))?;
            self.enqueue_control(drone, attempt, &request_id.to_string(), payload, false)
        })
    }
}
