//! Host-authorized adapter for the durable task handover store.

use noko_sqlitex::turso::params;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use async_graphql::{ScalarType, async_trait::async_trait};
use noko_clock::Clock;
use noko_session::{model::SessionSnapshot, store::StoreError};
use noko_store_sqlite::{SqliteStore, Tx};
use noko_work::{
    error::WorkStoreError,
    handover::{answer_schema::ValidatorOptions, model::HandoverPacket as DurablePacket},
    ids::{AttemptId, DecisionId, HandoverId, TaskId},
    records::{Decision, DecisionKind, DecisionProducer},
    task::{HandoverSinkKind, Task},
    workstore::{TransitionError, handover, lease, orphan, report, request, takeover},
};
use ring::rand::{SecureRandom, SystemRandom};
use serde_json::{Value, json};
use tokio::sync::Semaphore;
use uuid::Uuid;

use super::*;

#[path = "terminal.rs"]
mod terminal;

/// Host-derived worker placement; GraphQL input is never a source of authority.
#[derive(Clone)]
pub struct HandoverPlacement {
    pub host_id: String,
    pub traits: Vec<String>,
    pub backend: Option<String>,
    pub model: Option<String>,
}

/// Durable identity selected in the same transaction as the transition.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HandoverRuntimeBinding {
    pub task_id: String,
    pub attempt_id: String,
    pub session_id: String,
    pub fence: u64,
    pub host_id: String,
}

/// Result of a request transaction and its optional post-commit delivery.
pub type HandoverRequestAdmission =
    Result<Option<(HandoverRuntimeBinding, String, noko_clock::InstantUtc)>, HandoverErrorCode>;

/// Host-owned authorization and runtime integration.
pub trait HandoverHost: Send + Sync + 'static {
    /// Authorize an authenticated principal for a task operation.
    fn authorize(
        &self,
        principal: &RegistryPrincipal,
        task_id: Option<&str>,
    ) -> Result<(), HandoverErrorCode>;
    /// Derive placement from authenticated host state.
    fn placement(
        &self,
        principal: &RegistryPrincipal,
    ) -> Result<HandoverPlacement, HandoverErrorCode>;
    /// Verify existing proof that the runtime delivered the immediate handover signal.
    fn confirm_cancellation(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
    ) -> Result<(), HandoverErrorCode>;
    /// Deliver an already committed request to the exact live runtime, if admitted.
    fn deliver_cancellation(
        &self,
        _principal: &RegistryPrincipal,
        _binding: &HandoverRuntimeBinding,
        _request_id: &str,
        _root: &Path,
        _now: noko_clock::InstantUtc,
    ) -> Result<(), HandoverErrorCode> {
        Err(HandoverErrorCode::Conflict)
    }
    /// Serialize request commit and delivery against the owning attempt's settlement.
    fn request_with_delivery(
        &self,
        principal: &RegistryPrincipal,
        _task_id: &str,
        root: &Path,
        request: &mut dyn FnMut(Option<&HandoverRuntimeBinding>) -> HandoverRequestAdmission,
    ) -> Result<(), HandoverErrorCode> {
        if let Some((binding, request_id, now)) = request(None)? {
            self.deliver_cancellation(principal, &binding, &request_id, root, now)?;
        }
        Ok(())
    }
    /// Verify that the runtime observed the terminal or suspended report.
    fn verify_report(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        snapshot: &SessionSnapshot,
    ) -> Result<(), HandoverErrorCode>;
    /// Prepare a verified continuation for a suspended worker report.
    fn continuation(
        &self,
        principal: &RegistryPrincipal,
        binding: &HandoverRuntimeBinding,
        snapshot: &SessionSnapshot,
    ) -> Result<Option<DurablePacket>, HandoverErrorCode>;
}

/// Production adapter over a host-selected work root and initialized SQLite store.
pub struct HostTaskHandoverProvider {
    root: PathBuf,
    store: Arc<SqliteStore>,
    host: Arc<dyn HandoverHost>,
    clock: Arc<dyn Clock>,
    permits: Arc<Semaphore>,
}

impl HostTaskHandoverProvider {
    /// Reconcile an expired owner for a committed immediate handover request.
    ///
    /// Local orchestration supplies the previously observed binding and request;
    /// the trusted host placement and durable records must still match it.
    pub async fn reconcile_expired_owner(
        &self,
        actor: &RegistryPrincipal,
        binding: HandoverRuntimeBinding,
        request_id: String,
    ) -> Result<u64, HandoverErrorCode> {
        self.host.authorize(actor, Some(&binding.task_id))?;
        let placement = self.host.placement(actor)?;
        if binding.host_id != placement.host_id || placement.host_id.is_empty() {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let store = self.store.clone();
        let clock = self.clock.clone();
        let host = self.host.clone();
        let actor = actor.clone();
        let root = self.root.clone();
        self.run(move || {
            let mut result = None;
            host.request_with_delivery(&actor, &binding.task_id, &root, &mut |expected| {
                if expected.is_some_and(|expected| expected != &binding) {
                    return Err(HandoverErrorCode::Conflict);
                }
                result = Some(transaction(&store, |tx| {
                    orphan::reconcile_expired_owner(
                        tx,
                        orphan::ReconcileExpiredOwner {
                            request_id: &request_id,
                            task_id: &binding.task_id,
                            attempt_id: &binding.attempt_id,
                            session_id: &binding.session_id,
                            host_id: &placement.host_id,
                            fence: binding.fence,
                            now: clock.now(),
                        },
                    )
                    .map_err(work_error)
                })?);
                Ok(None)
            })?;
            result.ok_or(HandoverErrorCode::Internal)
        })
        .await
    }

    /// Construct with trusted host-selected storage and a nonzero concurrency bound.
    #[must_use]
    pub fn new(
        root: PathBuf,
        store: Arc<SqliteStore>,
        host: Arc<dyn HandoverHost>,
        clock: Arc<dyn Clock>,
        concurrency: std::num::NonZeroUsize,
    ) -> Self {
        Self {
            root,
            store,
            host,
            clock,
            permits: Arc::new(Semaphore::new(concurrency.get())),
        }
    }

    async fn run<T: Send + 'static>(
        &self,
        f: impl FnOnce() -> Result<T, HandoverErrorCode> + Send + 'static,
    ) -> Result<T, HandoverErrorCode> {
        let permit = self
            .permits
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| HandoverErrorCode::Internal)?;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            f()
        })
        .await
        .map_err(|_| HandoverErrorCode::Internal)?
    }
}

fn transaction<T>(
    store: &SqliteStore,
    f: impl FnOnce(&Tx<'_>) -> Result<T, HandoverErrorCode>,
) -> Result<T, HandoverErrorCode> {
    let mut failure = None;
    let result = store.immediate_transaction(|tx| match f(tx) {
        Ok(value) => Ok(value),
        Err(error) => {
            failure = Some(error);
            Err(StoreError::Backend("handover transition failed".into()))
        }
    });
    result.map_err(|_| failure.unwrap_or(HandoverErrorCode::Internal))
}

// Handover cannot yet carry the version-two timeout contract to its successor.
// Inspect the source in the same write transaction, before reserving a lease.
fn ensure_takeover_admission(
    tx: &Tx<'_>,
    task: &TaskId,
    handover: &HandoverId,
) -> Result<(), HandoverErrorCode> {
    let (owner, admission): (bool, Option<Vec<u8>>) = tx
        .connection()
        .query_row(
            "SELECT o.session_id IS NOT NULL, a.admission_json FROM work_handovers h
             LEFT JOIN workflow_execution_owners o ON o.session_id=h.session_id
             LEFT JOIN workflow_execution_admissions a ON a.session_id=h.session_id
             WHERE h.id=?1 AND h.task_id=?2 AND h.session_id IS NOT NULL",
            params![handover.as_str(), task.as_str()],
            |row| Ok((row.get::<_, i64>(0).map(|v| v != 0)?, row.get(1)?)),
        )
        .map_err(|_| HandoverErrorCode::Conflict)?;
    match admission {
        None if !owner => Ok(()),
        Some(bytes) => {
            let value: Value =
                serde_json::from_slice(&bytes).map_err(|_| HandoverErrorCode::Conflict)?;
            if value.get("defaultTimeoutMs").is_some() {
                return Err(HandoverErrorCode::Conflict);
            }
            if value.get("version").and_then(Value::as_u64) == Some(1) {
                return Ok(());
            }
            // Work Start has its own admission format. Accept it only when its
            // immutable identity matches the durable source claim, attempt,
            // placement and lease, including after the report released the lease.
            let exact: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM work_handovers h
                 JOIN workflow_execution_owners o ON o.session_id=h.session_id
                 JOIN workflow_execution_admissions d ON d.session_id=h.session_id
                 JOIN workflow_session_claims c ON c.session_id=h.session_id AND c.owner=o.owner
                 JOIN work_attempts a ON a.session_id=h.session_id AND a.task_id=h.task_id
                 JOIN work_leases l ON l.session_id=a.session_id
                 JOIN work_evidence e ON e.id='evidence-placement-' || a.attempt_id
                     AND e.task_id=a.task_id AND e.session_id=a.session_id
                 WHERE h.id=?1 AND h.task_id=?2 AND c.phase='released'
                   AND json_extract(d.admission_json,'$.kind')='workStart'
                   AND json_extract(d.admission_json,'$.taskId')=a.task_id
                   AND json_extract(d.admission_json,'$.attemptId')=a.attempt_id
                   AND json_extract(d.admission_json,'$.sessionId')=a.session_id
                   AND json_extract(d.admission_json,'$.workflowId')=o.workflow_name
                   AND json_extract(d.admission_json,'$.attemptGeneration')=a.generation
                   AND json_extract(d.admission_json,'$.claimGeneration')=c.generation
                   AND json_extract(d.admission_json,'$.fence')=l.fence
                   AND json_extract(e.payload_json,'$.kind')='placement'
                   AND json_extract(d.admission_json,'$.hostId')=json_extract(e.payload_json,'$.hostId'))",
                params![handover.as_str(), task.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(|_| HandoverErrorCode::Conflict)?;
            exact.then_some(()).ok_or(HandoverErrorCode::Conflict)
        }
        None => Err(HandoverErrorCode::Conflict),
    }
}
fn transition(error: TransitionError) -> HandoverErrorCode {
    match error {
        TransitionError::NotFound => HandoverErrorCode::NotFound,
        TransitionError::InvalidInput => HandoverErrorCode::InvalidInput,
        TransitionError::Conflict => HandoverErrorCode::Conflict,
        TransitionError::Unauthorized => HandoverErrorCode::Unauthorized,
        TransitionError::Store(error) => work_error(error),
    }
}
fn work_error(error: WorkStoreError) -> HandoverErrorCode {
    match error {
        WorkStoreError::InvalidAnswerSchema(_)
        | WorkStoreError::UnsupportedAnswerSchemaKeyword(_)
        | WorkStoreError::AnswerMustBeObject
        | WorkStoreError::AnswerSchemaRejected(_) => HandoverErrorCode::InvalidInput,
        WorkStoreError::CancellationPending
        | WorkStoreError::CheckpointFailed
        | WorkStoreError::VersionConflict
        | WorkStoreError::LiveAttemptExists
        | WorkStoreError::UnansweredQuestions => HandoverErrorCode::Conflict,
        _ => HandoverErrorCode::Internal,
    }
}
fn id(prefix: &str) -> String {
    format!("{prefix}-{}", Uuid::new_v4())
}
fn wire(value: Value) -> Result<WorkflowJsonObject, HandoverErrorCode> {
    WorkflowJsonObject::new(value).ok_or(HandoverErrorCode::Internal)
}
fn json_value(value: &WorkflowJsonObject) -> Result<Value, HandoverErrorCode> {
    value
        .to_value()
        .into_json()
        .map_err(|_| HandoverErrorCode::InvalidInput)
}
fn field<'a>(value: &'a Value, key: &str) -> Result<&'a str, HandoverErrorCode> {
    value
        .get(key)
        .and_then(Value::as_str)
        .ok_or(HandoverErrorCode::Internal)
}
fn packet(stored: handover::StoredHandover) -> Result<HandoverPacket, HandoverErrorCode> {
    let value = serde_json::to_value(&stored.packet).map_err(|_| HandoverErrorCode::Internal)?;
    let reason = value.get("reason").ok_or(HandoverErrorCode::Internal)?;
    Ok(HandoverPacket {
        handover_id: field(&value, "id")?.into(),
        task_id: stored.task_id,
        digest: stored.packet.digest,
        reason_kind: field(reason, "kind")?.into(),
        resume_step_id: value
            .pointer("/contract/resumeStepId")
            .and_then(Value::as_str)
            .ok_or(HandoverErrorCode::Internal)?
            .into(),
        brief: value
            .get("brief")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .into(),
        packet: wire(value)?,
    })
}
#[async_trait]
impl TaskHandoverProvider for HostTaskHandoverProvider {
    async fn task_handover(
        &self,
        actor: &RegistryPrincipal,
        task_id: String,
        handover_id: Option<String>,
    ) -> Result<Option<HandoverPacket>, HandoverErrorCode> {
        self.host.authorize(actor, Some(&task_id))?;
        let root = self.root.clone();
        self.run(move || {
            let record = match handover_id {
                Some(id) => handover::load_handover(&root, &id),
                None => handover::latest_handover(&root, &task_id),
            }
            .map_err(work_error)?;
            match record {
                Some(record) if record.task_id == task_id => packet(record).map(Some),
                Some(_) => Err(HandoverErrorCode::NotFound),
                None => Ok(None),
            }
        })
        .await
    }
    async fn tasks_awaiting_handover(
        &self,
        actor: &RegistryPrincipal,
        traits: Option<Vec<String>>,
    ) -> Result<Vec<TaskHandoverSummary>, HandoverErrorCode> {
        self.host.authorize(actor, None)?;
        let root = self.root.clone();
        let host = self.host.clone();
        let actor = actor.clone();
        self.run(move || {
            let mut result = Vec::new();
            // Index into `result` plus the question id of each summary that needs an
            // answer lookup; resolved with one batched read after the loop.
            let mut lookups: Vec<(usize, String, String)> = Vec::new();
            for item in handover::awaiting_handovers(&root).map_err(work_error)? {
                if host
                    .authorize(&actor, Some(&item.handover.task_id))
                    .is_err()
                {
                    continue;
                }
                let value = serde_json::to_value(&item.handover.packet)
                    .map_err(|_| HandoverErrorCode::Internal)?;
                let reason = value.get("reason").ok_or(HandoverErrorCode::Internal)?;
                let kind = field(reason, "kind")?;
                let required_traits: Vec<String> = reason
                    .pointer("/presence/traits")
                    .cloned()
                    .map(serde_json::from_value)
                    .transpose()
                    .map_err(|_| HandoverErrorCode::Internal)?
                    .unwrap_or_default();
                if traits.as_ref().is_some_and(|provided| {
                    !required_traits.iter().all(|item| provided.contains(item))
                }) {
                    continue;
                }
                let question = reason.get("question");
                let question_id = question.and_then(|q| q.get("id")).and_then(Value::as_str);
                if kind == "userInputRequired" {
                    let question_id = question_id.ok_or(HandoverErrorCode::Internal)?;
                    lookups.push((result.len(), item.id.clone(), question_id.to_owned()));
                }
                result.push(TaskHandoverSummary {
                    task_id: item.handover.task_id,
                    handover_id: item.id,
                    reason_kind: kind.into(),
                    required_traits,
                    needs_answer: false,
                    question_text: question
                        .and_then(|q| q.get("text"))
                        .and_then(Value::as_str)
                        .map(str::to_owned),
                    created_at: field(&value, "createdAt")?.into(),
                });
            }
            let pairs: Vec<(&str, &str)> = lookups
                .iter()
                .map(|(_, handover_id, question_id)| (handover_id.as_str(), question_id.as_str()))
                .collect();
            let answers = handover::latest_answers(&root, &pairs).map_err(work_error)?;
            for ((index, _, _), answer) in lookups.iter().zip(answers) {
                result[*index].needs_answer = answer.is_none();
            }
            Ok(result)
        })
        .await
    }
    async fn request_task_handover(
        &self,
        actor: &RegistryPrincipal,
        input: RequestTaskHandoverInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
        self.host.authorize(actor, Some(&input.task_id))?;
        if input.reason.trim().is_empty() {
            return Err(HandoverErrorCode::InvalidInput);
        }
        let sinks: Vec<HandoverSinkKind> = input
            .sinks
            .unwrap_or_default()
            .into_iter()
            .map(|sink| match sink.as_str() {
                "store" => Ok(HandoverSinkKind::Store),
                "gitRef" => Ok(HandoverSinkKind::GitRef),
                "file" => Ok(HandoverSinkKind::File),
                "command" => Ok(HandoverSinkKind::Command),
                _ => Err(HandoverErrorCode::InvalidInput),
            })
            .collect::<Result<_, _>>()?;
        let store = self.store.clone();
        let clock = self.clock.clone();
        let actor = actor.clone();
        let host = self.host.clone();
        let root = self.root.clone();
        self.run(move || {
            let mut output = None;
            host.request_with_delivery(&actor, &input.task_id, &root, &mut |expected| {
            let result = transaction(&store, |tx| {
                let now = clock.now();
                if let Some(expected) = expected {
                    let fence = expected.fence.to_string();
                    let matched: bool = tx.connection().query_row(
                        "SELECT EXISTS(SELECT 1 FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id JOIN work_evidence e ON e.id=('evidence-placement-' || a.attempt_id) AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE a.task_id=?1 AND a.attempt_id=?2 AND a.session_id=?3 AND a.state='running' AND l.fence=?4 AND json_extract(e.payload_json, '$.hostId')=?5)",
                        params![expected.task_id.as_str(), expected.attempt_id.as_str(), expected.session_id.as_str(), fence.as_str(), expected.host_id.as_str()],
                        |row| row.get::<_, i64>(0).map(|v| v != 0),
                    ).map_err(|_| HandoverErrorCode::Internal)?;
                    if !matched { return Err(HandoverErrorCode::Conflict); }
                }
                let request_id = id("handover-request");
                request::request(
                    tx,
                    request::RequestInput {
                        request_id: &request_id,
                        task_id: &input.task_id,
                        reason: &input.reason,
                        immediate: input.immediate.unwrap_or(false),
                        target: input.target.as_deref(),
                        sinks: &sinks,
                        requested_at: now,
                    },
                )
                .map_err(work_error)
            })?;
            let mut delivery = None;
            if result.immediate {
                let binding = transaction(&store, |tx| {
                    let (session, fence, evidence): (String, i64, String) = tx.connection().query_row(
                        "SELECT a.session_id,l.fence,e.payload_json FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id JOIN work_evidence e ON e.id=('evidence-placement-' || a.attempt_id) AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE a.task_id=?1 AND a.attempt_id=?2",
                        params![&result.task_id, &result.attempt_id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
                    ).map_err(|_| HandoverErrorCode::Unauthorized)?;
                    let evidence: Value = serde_json::from_str(&evidence).map_err(|_| HandoverErrorCode::Internal)?;
                    Ok(HandoverRuntimeBinding {
                        task_id: result.task_id.clone(), attempt_id: result.attempt_id.clone(), session_id: session,
                        fence: u64::try_from(fence).map_err(|_| HandoverErrorCode::Internal)?,
                        host_id: evidence.get("hostId").and_then(Value::as_str).ok_or(HandoverErrorCode::Unauthorized)?.to_owned(),
                    })
                })?;
                delivery = Some((binding, result.request_id.clone(), clock.now()));
            }
            output = Some(result);
            Ok(delivery)
            })?;
            let result = output.ok_or(HandoverErrorCode::Internal)?;
            Ok(TaskHandoverMutationPayload {
                task_id: Some(result.task_id),
                task_state: Some("running".into()),
                decision_kind: None,
                request_id: Some(result.request_id),
                errors: vec![],
            })
        })
        .await
    }
    async fn answer_task(
        &self,
        actor: &RegistryPrincipal,
        input: AnswerTaskInput,
    ) -> Result<TaskHandoverMutationPayload, HandoverErrorCode> {
        self.host.authorize(actor, Some(&input.task_id))?;
        if input
            .principal
            .as_ref()
            .is_some_and(|principal| principal != &actor.id)
        {
            return Err(HandoverErrorCode::Unauthorized);
        }
        let root = self.root.clone();
        let store = self.store.clone();
        let actor = actor.clone();
        let clock = self.clock.clone();
        self.run(move || {
            let packet = handover::latest_handover(&root, &input.task_id)
                .map_err(work_error)?
                .ok_or(HandoverErrorCode::NotFound)?;
            let packet_id = packet
                .packet
                .properties
                .get("id")
                .and_then(Value::as_str)
                .ok_or(HandoverErrorCode::Internal)?;
            transaction(&store, |tx| {
                let decision = Decision {
                    id: DecisionId::new(id("decision"))
                        .map_err(|_| HandoverErrorCode::InvalidInput)?,
                    task_id: TaskId::new(input.task_id.clone())
                        .map_err(|_| HandoverErrorCode::InvalidInput)?,
                    attempt_id: None,
                    producer: DecisionProducer::Human,
                    kind: DecisionKind::Answer {
                        handover_id: HandoverId::new(packet_id)
                            .map_err(|_| HandoverErrorCode::InvalidInput)?,
                        question_id: input.question_id,
                        answer: json_value(&input.answer)?,
                    },
                    reason: actor.id,
                    caused_by: vec![],
                    created_at: clock.now(),
                };
                handover::record_answer(
                    tx,
                    &decision,
                    handover::AnswerIds {
                        evidence_id: &id("evidence"),
                        reservation_id: &id("reservation"),
                    },
                    &ValidatorOptions::default(),
                )
                .map_err(work_error)?;
                Ok(TaskHandoverMutationPayload {
                    task_id: Some(input.task_id),
                    task_state: Some("scheduled".into()),
                    decision_kind: Some("answer".into()),
                    request_id: None,
                    errors: vec![],
                })
            })
        })
        .await
    }
    async fn takeover_task(
        &self,
        actor: &RegistryPrincipal,
        input: TakeoverTaskInput,
    ) -> Result<TakeoverTaskPayload, HandoverErrorCode> {
        self.host.authorize(actor, Some(&input.task_id))?;
        let placement = self.host.placement(actor)?;
        if input
            .host_id
            .as_ref()
            .is_some_and(|host| host != &placement.host_id)
            || input
                .traits
                .as_ref()
                .is_some_and(|traits| traits != &placement.traits)
            || input.backend != placement.backend
            || input.model != placement.model
        {
            return Err(HandoverErrorCode::Unauthorized);
        }
        if input.force_orphan == Some(true) {
            let store = self.store.clone();
            let task_id = input.task_id.clone();
            let now = self.clock.now();
            let (binding, request_id) = self
                .run(move || force_orphan::expired_owner(&store, &task_id, now))
                .await?
                .ok_or(HandoverErrorCode::Conflict)?;
            self.reconcile_expired_owner(actor, binding, request_id)
                .await?;
        }
        let store = self.store.clone();
        let clock = self.clock.clone();
        self.run(move || {
            let mut credential = [0u8; 32];
            SystemRandom::new()
                .fill(&mut credential)
                .map_err(|_| HandoverErrorCode::Internal)?;
            let task_id =
                TaskId::new(input.task_id).map_err(|_| HandoverErrorCode::InvalidInput)?;

            let attempt_id =
                AttemptId::new(id("attempt")).map_err(|_| HandoverErrorCode::Internal)?;
            let decision_id =
                DecisionId::new(id("decision")).map_err(|_| HandoverErrorCode::Internal)?;
            let session_id = id("session");
            transaction(&store, |tx| {
                let handover_id = match input.handover_id.as_deref() {
                    Some(id) => id.to_owned(),
                    None => force_orphan::latest_handover_id(tx, task_id.as_str())?
                        .ok_or(HandoverErrorCode::NotFound)?,
                };
                let handover_id =
                    HandoverId::new(handover_id).map_err(|_| HandoverErrorCode::InvalidInput)?;
                ensure_takeover_admission(tx, &task_id, &handover_id)?;
                let now = clock.now();
                let reservation = takeover::reserve(
                    tx,
                    takeover::TakeoverInput {
                        task_id: &task_id,
                        handover_id: &handover_id,
                        attempt_id: &attempt_id,
                        session_id: &session_id,
                        decision_id: &decision_id,
                        host_id: &placement.host_id,
                        traits: &placement.traits,
                        backend: placement.backend.as_deref(),
                        model: placement.model.as_deref(),
                        lease_credential: &credential,
                        now,
                    },
                )
                .map_err(transition)?;
                tx.connection()
                    .execute_batch(
                        "CREATE TABLE IF NOT EXISTS handover_no_timeout_admissions (
                            session_id TEXT PRIMARY KEY, task_id TEXT NOT NULL,
                            attempt_id TEXT NOT NULL, fence INTEGER NOT NULL,
                            host_id TEXT NOT NULL
                        )",
                    )
                    .map_err(|_| HandoverErrorCode::Internal)?;
                tx.connection()
                    .execute(
                        "INSERT INTO handover_no_timeout_admissions VALUES(?1,?2,?3,?4,?5)",
                        params![
                            session_id.as_str(),
                            task_id.as_str(),
                            attempt_id.as_str(),
                            &reservation.fence.to_string(),
                            placement.host_id.as_str(),
                        ],
                    )
                    .map_err(|_| HandoverErrorCode::Internal)?;
                let answer = reservation
                    .answer
                    .map(|answer| {
                        let DecisionKind::Answer {
                            question_id,
                            answer: value,
                            ..
                        } = answer.kind
                        else {
                            return Err(HandoverErrorCode::Internal);
                        };
                        Ok(HandoverAnswer {
                            question_id,
                            payload: wire(value)?,
                            answered_by: wire(json!({"id": answer.reason}))?,
                            answered_at: answer.created_at.to_rfc3339(),
                        })
                    })
                    .transpose()?;
                Ok(TakeoverTaskPayload {
                    host_id: Some(placement.host_id.clone()),
                    attempt_id: Some(reservation.attempt.id.to_string()),
                    session_id: Some(reservation.attempt.session_id),
                    fence: Some(
                        i32::try_from(reservation.fence)
                            .map_err(|_| HandoverErrorCode::Internal)?,
                    ),
                    expires_at: Some(reservation.expires_at.to_rfc3339()),
                    heartbeat_token: Some(encode_lease_token(&credential)),
                    heartbeat_ms: Some(
                        i32::try_from(reservation.heartbeat_ms)
                            .map_err(|_| HandoverErrorCode::Internal)?,
                    ),
                    packet: Some(packet(reservation.handover)?),
                    answer,
                    errors: vec![],
                })
            })
        })
        .await
    }
    async fn heartbeat_attempt(
        &self,
        actor: &RegistryPrincipal,
        attempt_id: String,
        token_string: String,
    ) -> Result<LeaseStatePayload, HandoverErrorCode> {
        let credential = decode_lease_token(&token_string)?;
        let placement = self.host.placement(actor)?;
        let actor = actor.clone();
        let host = self.host.clone();
        let store = self.store.clone();
        let clock = self.clock.clone();
        self.run(move || {
            transaction(&store, |tx| {
                let now = clock.now();
                let (session, fence, task) =
                    authenticate(tx, &attempt_id, &credential, &placement.host_id)?;
                host.authorize(&actor, Some(task.id.as_str()))?;
                let ttl = task.guard.lease.unwrap_or_default().ttl_ms;
                let ttl = i64::try_from(ttl).map_err(|_| HandoverErrorCode::Conflict)?;
                let millis = now
                    .timestamp_millis()
                    .checked_add(ttl)
                    .ok_or(HandoverErrorCode::Conflict)?;
                let expires = noko_clock::InstantUtc::from_timestamp_millis(millis)
                    .ok_or(HandoverErrorCode::Conflict)?;
                if !lease::heartbeat(tx, &session, fence, now, expires).map_err(work_error)? {
                    return Err(HandoverErrorCode::Conflict);
                }
                let actual: String = tx
                    .connection()
                    .query_row(
                        "SELECT expires_at FROM work_leases WHERE session_id=?1",
                        params![&session],
                        |row| row.get(0),
                    )
                    .map_err(|_| HandoverErrorCode::Internal)?;
                Ok(LeaseStatePayload {
                    attempt_id,
                    fence: i32::try_from(fence).map_err(|_| HandoverErrorCode::Internal)?,
                    expires_at: Some(actual),
                    fenced: false,
                    errors: vec![],
                })
            })
        })
        .await
    }
    async fn report_attempt(
        &self,
        actor: &RegistryPrincipal,
        input: ReportAttemptInput,
    ) -> Result<ReportAttemptPayload, HandoverErrorCode> {
        let credential = decode_lease_token(&input.token)?;
        let placement = self.host.placement(actor)?;
        let snapshot: SessionSnapshot = serde_json::from_value(json_value(&input.snapshot)?)
            .map_err(|_| HandoverErrorCode::InvalidInput)?;
        let deliverables = input
            .deliverables
            .iter()
            .map(json_value)
            .collect::<Result<Vec<_>, _>>()?;
        let actor = actor.clone();
        let host = self.host.clone();
        let store = self.store.clone();
        let clock = self.clock.clone();
        self.run(move || {
            transaction(&store, |tx| {
                let now = clock.now();
                let attempt_id = AttemptId::new(input.attempt_id)
                    .map_err(|_| HandoverErrorCode::InvalidInput)?;
                let (session, fence, task) =
                    authenticate(tx, attempt_id.as_str(), &credential, &placement.host_id)?;
                host.authorize(&actor, Some(task.id.as_str()))?;
                let binding = HandoverRuntimeBinding {
                    task_id: task.id.to_string(),
                    attempt_id: attempt_id.to_string(),
                    session_id: session,
                    fence,
                    host_id: placement.host_id.clone(),
                };
                let preflight = report::ReportInput {
                    attempt_id: &attempt_id,
                    fence,
                    lease_credential: &credential,
                    snapshot: &snapshot,
                    deliverables: &deliverables,
                    handover: None,
                    now,
                };
                let disposition =
                    if let Some(receipt) = report::authorize(tx, &preflight).map_err(transition)? {
                        receipt
                    } else {
                        // A staged suspension is durable evidence from the trusted
                        // runtime. It remains usable after the host registry is lost
                        // on restart, provided the authenticated placement and exact
                        // persisted snapshot still match.
                        let continuation = match host.verify_report(&actor, &binding, &snapshot) {
                            Ok(()) => host.continuation(&actor, &binding, &snapshot)?,
                            Err(HandoverErrorCode::Unauthorized) => {
                                let placement_matches: bool = tx.connection().query_row(
                                    "SELECT EXISTS(SELECT 1 FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3 AND json_extract(payload_json, '$.kind')='placement' AND json_extract(payload_json, '$.hostId')=?4)",
                                    params![&format!("evidence-placement-{}", binding.attempt_id), &binding.task_id, &binding.session_id, &binding.host_id],
                                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                                ).map_err(|_| HandoverErrorCode::Internal)?;
                                let candidate = report::read_suspension_candidate(tx, &attempt_id, fence, now)
                                    .map_err(transition)?;
                                match candidate {
                                    Some((trusted, packet)) if placement_matches && trusted == snapshot => Some(packet),
                                    _ if terminal::verify(tx, &binding, &attempt_id, &credential, now, &snapshot)? => None,
                                    _ => return Err(HandoverErrorCode::Unauthorized),
                                }
                            }
                            Err(error) => return Err(error),
                        };
                        report::reconcile(
                            tx,
                            report::ReportInput {
                                handover: continuation.as_ref(),
                                ..preflight
                            },
                        )
                        .map_err(transition)?
                    };
                let state = serde_json::to_value(disposition.task_state)
                    .map_err(|_| HandoverErrorCode::Internal)?
                    .as_str()
                    .ok_or(HandoverErrorCode::Internal)?
                    .to_owned();
                Ok(ReportAttemptPayload {
                    attempt_id: Some(disposition.attempt_id.to_string()),
                    task_state: Some(state),
                    decision_kind: disposition.decision_kind,
                    handover_id: disposition.handover_id.map(|id| id.to_string()),
                    errors: vec![],
                })
            })
        })
        .await
    }
}

// Credential, task and recorded host are read under the same write transaction as the transition.
fn authenticate(
    tx: &Tx<'_>,
    attempt_id: &str,
    credential: &[u8],
    host_id: &str,
) -> Result<(String, u64, Task), HandoverErrorCode> {
    let (session, fence, stored_digest, task_payload, evidence): (String, i64, Option<String>, String, String) = tx.connection().query_row(
        "SELECT a.session_id,l.fence,l.credential_digest,t.payload_json,e.payload_json FROM work_attempts a JOIN work_leases l ON l.session_id=a.session_id JOIN work_tasks t ON t.id=a.task_id JOIN work_evidence e ON e.id=('evidence-placement-' || a.attempt_id) AND e.task_id=a.task_id AND e.session_id=a.session_id WHERE a.attempt_id=?1", params![attempt_id], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?,row.get(4)?)),
    ).map_err(|_| HandoverErrorCode::Unauthorized)?;
    let evidence: Value =
        serde_json::from_str(&evidence).map_err(|_| HandoverErrorCode::Internal)?;
    if evidence.get("hostId").and_then(Value::as_str) != Some(host_id) {
        return Err(HandoverErrorCode::Unauthorized);
    }
    // Report reconciliation clears the live credential; its receipt validates the credential on replay.
    if let Some(stored) = stored_digest {
        let actual = lease::credential_digest(credential);
        let a = stored.as_bytes();
        let b = actual.as_bytes();
        if a.len() != b.len() || a.iter().zip(b).fold(0u8, |diff, (x, y)| diff | (x ^ y)) != 0 {
            return Err(HandoverErrorCode::Unauthorized);
        }
    }
    let task = serde_json::from_str(&task_payload).map_err(|_| HandoverErrorCode::Internal)?;
    Ok((
        session,
        u64::try_from(fence).map_err(|_| HandoverErrorCode::Internal)?,
        task,
    ))
}
