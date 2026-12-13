//! Atomic credential-bound reconciliation for remote attempt reports.

mod suspension;
pub use suspension::{
    RequestedSuspensionInput, read_suspension_candidate, read_takeover_continuation,
    stage_requested_suspension, stage_suspension,
};

use chrono::{DateTime, Utc};
use noko_session::{
    model::{ExecutionStatus, SessionSnapshot, SessionStatus},
    store::StoreError,
};
use noko_sqlitex::turso::{Connection, OptionalExtension, params};
use noko_store_sqlite::{Tx, session};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{TransitionError, cancel, deliverable, lease, terminal_policy, transition::*};
use crate::{
    attempt::Attempt,
    decide::completion::{CompletionVerdict, evaluate_completion},
    enums::{AttemptState, LaunchPhase, TaskState, ViolationAction},
    evidence::projector,
    handover::model::{HandoverPacket, PACKET_MAX_BYTES},
    ids::{AttemptId, EvidenceId, HandoverId},
    model::TaskPlan,
    records::{Decision, DecisionKind, DecisionProducer},
    task::Task,
};

const REPORT_MAX_BYTES: usize = 4 * 1024 * 1024;

/// A remote report plus an optional continuation packet prepared by the host.
pub struct ReportInput<'a> {
    pub attempt_id: &'a AttemptId,
    pub fence: u64,
    pub lease_credential: &'a [u8],
    pub snapshot: &'a SessionSnapshot,
    pub deliverables: &'a [Value],
    pub handover: Option<&'a HandoverPacket>,
    pub now: DateTime<Utc>,
}

/// Stable disposition returned for both the first commit and an exact retry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReportDisposition {
    pub attempt_id: AttemptId,
    pub task_state: TaskState,
    pub decision_kind: Option<String>,
    pub handover_id: Option<HandoverId>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Receipt {
    fence: u64,
    fingerprint: String,
    credential_digest: String,
    expires_at: DateTime<Utc>,
    disposition: ReportDisposition,
}

/// Resolve an attempt's durable lease fence when a wire report only carries
/// its attempt ID and token. Use the result in the same immediate transaction.
pub fn lease_fence(tx: &Tx<'_>, attempt_id: &AttemptId) -> Result<u64, TransitionError> {
    let fence: i64 = tx.connection().query_row(
        "SELECT l.fence FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.attempt_id=?1",
        params![attempt_id.as_str()], |row| row.get(0),
    ).optional().map_err(backend)?.ok_or(TransitionError::NotFound)?;
    u64::try_from(fence).map_err(backend)
}

/// Authorize a report before invoking host callbacks, within the reconciliation transaction.
/// An exact receipt retry returns its recorded disposition without invoking callbacks.
pub fn authorize(
    tx: &Tx<'_>,
    input: &ReportInput<'_>,
) -> Result<Option<ReportDisposition>, TransitionError> {
    if input.lease_credential.is_empty() {
        return Err(TransitionError::Unauthorized);
    }
    if !matches!(
        input.snapshot.status,
        SessionStatus::Completed
            | SessionStatus::Failed
            | SessionStatus::Cancelled
            | SessionStatus::Suspended
    ) || input.snapshot.updated_at < input.snapshot.created_at
    {
        return Err(TransitionError::InvalidInput);
    }
    deliverable::checkpoint_failed(input.deliverables)?;
    let mut payload =
        serde_json::to_value((input.snapshot, input.deliverables)).map_err(backend)?;
    payload.sort_all_objects();
    let bytes = serde_json::to_vec(&payload).map_err(backend)?;
    if bytes.len() > REPORT_MAX_BYTES {
        return Err(TransitionError::InvalidInput);
    }
    let credential = lease::credential_digest(input.lease_credential);
    let conn = tx.connection();
    let attempt = load_attempt(conn, input.attempt_id.as_str())?;
    let receipt_id = format!("evidence-report-receipt-{}", input.attempt_id);
    if let Some(receipt) = read_receipt(conn, &receipt_id, &attempt)? {
        if receipt.credential_digest != credential
            || receipt.fence != input.fence
            || input.now >= receipt.expires_at
        {
            return Err(TransitionError::Unauthorized);
        }
        if receipt.fingerprint != lease::credential_digest(&bytes)
            || attempt.state != AttemptState::Reconciled
            || receipt.disposition.attempt_id != attempt.id
        {
            return Err(TransitionError::Conflict);
        }
        return Ok(Some(receipt.disposition));
    }
    let task = load_task(conn, attempt.task_id.as_str())?;
    require_live_lease(conn, &attempt, &task, input, &credential)?;
    require_snapshot(tx, &task, &attempt, input.snapshot)?;
    if input.snapshot.status == SessionStatus::Suspended {
        require_suspension_candidate(tx, input, false)?;
    }
    Ok(None)
}

/// Verify the live fence and write the whole disposition in one immediate
/// transaction. A same-payload retry with the original unexpired credential
/// can read its immutable receipt; it never acquires a lease or writes again.
pub fn reconcile(
    tx: &Tx<'_>,
    input: ReportInput<'_>,
) -> Result<ReportDisposition, TransitionError> {
    if input.lease_credential.is_empty() {
        return Err(TransitionError::Unauthorized);
    }
    if !matches!(
        input.snapshot.status,
        SessionStatus::Completed
            | SessionStatus::Failed
            | SessionStatus::Cancelled
            | SessionStatus::Suspended
    ) || (input.snapshot.status != SessionStatus::Suspended && input.handover.is_some())
        || input.snapshot.updated_at < input.snapshot.created_at
    {
        return Err(TransitionError::InvalidInput);
    }
    deliverable::checkpoint_failed(input.deliverables)?;
    // The fingerprint covers the worker report. A trusted host may construct a
    // fresh continuation candidate on a retry; the established disposition wins.
    let mut payload =
        serde_json::to_value((input.snapshot, input.deliverables)).map_err(backend)?;
    payload.sort_all_objects();
    let bytes = serde_json::to_vec(&payload).map_err(backend)?;
    if bytes.len() > REPORT_MAX_BYTES {
        return Err(TransitionError::InvalidInput);
    }
    let fingerprint = lease::credential_digest(&bytes);
    let credential = lease::credential_digest(input.lease_credential);
    atomic(tx, || reconcile_inner(tx, input, fingerprint, credential))
}

fn reconcile_inner(
    tx: &Tx<'_>,
    input: ReportInput<'_>,
    fingerprint: String,
    credential: String,
) -> Result<ReportDisposition, TransitionError> {
    let conn = tx.connection();
    let mut attempt = load_attempt(conn, input.attempt_id.as_str())?;
    let receipt_id = format!("evidence-report-receipt-{}", input.attempt_id);
    if let Some(receipt) = read_receipt(conn, &receipt_id, &attempt)? {
        if receipt.credential_digest != credential
            || receipt.fence != input.fence
            || input.now >= receipt.expires_at
        {
            return Err(TransitionError::Unauthorized);
        }
        if receipt.fingerprint != fingerprint
            || attempt.state != AttemptState::Reconciled
            || receipt.disposition.attempt_id != attempt.id
        {
            return Err(TransitionError::Conflict);
        }
        return Ok(receipt.disposition);
    }

    let mut task = load_task(conn, attempt.task_id.as_str())?;
    let expires_at = require_live_lease(conn, &attempt, &task, &input, &credential)?;
    require_snapshot(tx, &task, &attempt, input.snapshot)?;
    if input.snapshot.status == SessionStatus::Suspended && input.handover.is_none() {
        return Err(TransitionError::InvalidInput);
    }
    let handover_id = input
        .handover
        .map(|packet| packet_id(packet, &attempt, &task, input.snapshot))
        .transpose()?;
    if input.snapshot.status == SessionStatus::Suspended {
        require_suspension_candidate(tx, &input, true)?;
    }
    let cancellation = cancellation_flags(conn, &attempt.session_id)?;
    if (cancellation.0 || cancellation.1) && !(cancellation.1 && handover_id.is_some()) {
        return Err(crate::error::WorkStoreError::CancellationPending.into());
    }
    let policy_applicable = matches!(
        input.snapshot.status,
        SessionStatus::Completed | SessionStatus::Failed
    );
    let recorded = if policy_applicable {
        terminal_policy::recorded(tx, &task, &attempt)?
    } else {
        terminal_policy::Recorded::default()
    };
    let guards = if policy_applicable {
        terminal_policy::guard_evidence(tx, &task, &attempt, input.snapshot, &recorded)?
    } else {
        terminal_policy::Guards::default()
    };
    let projection = if handover_id.is_some() {
        None
    } else {
        Some(projector::project(&attempt.id, input.snapshot, &recorded.gates).map_err(backend)?)
    };
    let completion = projection.as_ref().map(|projection| {
        evaluate_completion(&task.completion, &projection.outcome, &recorded.ledger)
    });
    let (task_state, kind) =
        disposition(&task, completion.as_ref(), &guards, input.snapshot.status);
    let decision_kind = kind.as_ref().map(|(name, _)| (*name).to_owned());

    session::save(tx, input.snapshot).map_err(backend)?;
    save_report_evidence(conn, &attempt, input.deliverables, projection.as_ref())?;
    let mut guard_ids = Vec::new();
    for (index, evidence) in guards.evidence().into_iter().enumerate() {
        let id = EvidenceId::new(format!("evidence-report-guard-{}-{index}", attempt.id))
            .map_err(backend)?;
        write_evidence(
            conn,
            id.as_str(),
            task.id.as_str(),
            &attempt.session_id,
            &evidence,
        )?;
        guard_ids.push(id);
    }
    if let Some((_, kind)) = kind {
        let decision_id = crate::ids::DecisionId::new(format!("decision-report-{}", attempt.id))
            .map_err(backend)?;
        let decision = Decision {
            id: decision_id,
            task_id: task.id.clone(),
            attempt_id: Some(attempt.id.clone()),
            producer: DecisionProducer::System,
            kind,
            reason: "remote attempt report".into(),
            caused_by: guard_ids,
            created_at: input.now,
        };
        conn.execute(
            "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![
                decision.id.as_str(),
                task.id.as_str(),
                attempt.session_id,
                serde_json::to_string(&decision).map_err(backend)?
            ],
        )
        .map_err(backend)?;
    }
    if let (Some(packet), Some(id)) = (input.handover, &handover_id) {
        conn.execute(
            "INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES(?1,?2,?3,?4,?5,'sealed')",
            params![id.as_str(),task.id.as_str(),attempt.session_id,serde_json::to_string(packet).map_err(backend)?,packet.digest],
        ).map_err(backend)?;
        conn.execute(
            "UPDATE work_handover_requests SET consumed=1 WHERE session_id=?1 AND consumed=0",
            params![&attempt.session_id],
        )
        .map_err(backend)?;
        if cancellation.0 && cancellation.1 {
            cancel::acknowledge(tx, &attempt.session_id)?;
        }
    }

    let (prior_version, prior_fence) = (task.version, task.fence);
    task.state = task_state;
    task.version = advance(prior_version)?;
    task.fence = advance(prior_fence)?;
    update_task(conn, &task, prior_version, prior_fence)?;
    attempt.state = AttemptState::Reconciled;
    attempt.superseded_by_fence = Some(task.fence);
    attempt.outcome = projection.map(|value| value.outcome).or_else(|| {
        Some(crate::attempt::AttemptOutcome {
            session_status: input.snapshot.status,
            failure_kind: input.snapshot.failure_kind.clone(),
            gate_results: Vec::new(),
            costs: Vec::new(),
        })
    });
    let launch = attempt.launch.as_mut().ok_or(TransitionError::Conflict)?;
    launch.phase = LaunchPhase::Terminal;
    launch.updated_at = input.now;
    require_one(conn.execute(
        "UPDATE work_attempts SET state='reconciled',launch_phase='terminal',superseded_by_fence=?1,payload_json=?2 WHERE session_id=?3 AND state IN ('prepared','running')",
        params![num(task.fence)?,serde_json::to_string(&attempt).map_err(backend)?,attempt.session_id],
    ).map_err(backend)?)?;
    require_one(conn.execute(
        "UPDATE work_leases SET state='released',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2 AND credential_digest=?3",
        params![attempt.session_id,num(prior_fence)?,credential],
    ).map_err(backend)?)?;
    let disposition = ReportDisposition {
        attempt_id: attempt.id,
        task_state,
        decision_kind,
        handover_id,
    };
    let receipt = Receipt {
        fence: prior_fence,
        fingerprint,
        credential_digest: credential,
        expires_at,
        disposition: disposition.clone(),
    };
    write_evidence(
        conn,
        &receipt_id,
        task.id.as_str(),
        &attempt.session_id,
        &serde_json::to_value(receipt).map_err(backend)?,
    )?;
    Ok(disposition)
}

fn require_suspension_candidate(
    tx: &Tx<'_>,
    input: &ReportInput<'_>,
    require_packet: bool,
) -> Result<(), TransitionError> {
    let (snapshot, packet) =
        read_suspension_candidate(tx, input.attempt_id, input.fence, input.now)?
            .ok_or(TransitionError::Conflict)?;
    if snapshot != *input.snapshot || (require_packet && input.handover != Some(&packet)) {
        return Err(TransitionError::Conflict);
    }
    Ok(())
}

fn require_live_lease(
    conn: &Connection,
    attempt: &Attempt,
    task: &Task,
    input: &ReportInput<'_>,
    credential: &str,
) -> Result<DateTime<Utc>, TransitionError> {
    let authorized = matches!(
        (
            attempt.state,
            attempt.launch.as_ref().map(|launch| launch.phase)
        ),
        (AttemptState::Prepared, Some(LaunchPhase::Authorized))
            | (AttemptState::Running, Some(LaunchPhase::NodeStarted))
    );
    if !authorized
        || task.state != TaskState::Running
        || task.fence != input.fence
        || attempt.superseded_by_fence.is_some()
    {
        return Err(TransitionError::Unauthorized);
    }
    let expires: String = conn.query_row(
        "SELECT expires_at FROM work_leases WHERE session_id=?1 AND fence=?2 AND state='active' AND credential_digest=?3",
        params![attempt.session_id,num(input.fence)?,credential], |row| row.get(0),
    ).optional().map_err(backend)?.ok_or(TransitionError::Unauthorized)?;
    let expires = DateTime::parse_from_rfc3339(&expires)
        .map_err(backend)?
        .to_utc();
    if expires <= input.now {
        return Err(TransitionError::Unauthorized);
    }
    Ok(expires)
}

fn require_snapshot(
    tx: &Tx<'_>,
    task: &Task,
    attempt: &Attempt,
    snap: &SessionSnapshot,
) -> Result<(), TransitionError> {
    let Some(TaskPlan::Workflow { workflow }) = &task.plan else {
        return Err(TransitionError::Conflict);
    };
    if snap.session_id.as_str() != attempt.session_id
        || snap.workflow_id.as_str() != workflow.name
        || snap.root_session_id != snap.session_id
        || snap.parent_session_id.is_some()
    {
        return Err(TransitionError::InvalidInput);
    }
    match session::load(tx, &snap.session_id) {
        Ok(previous) if previous == *snap => Ok(()),
        Ok(previous)
            if !previous.status.is_terminal()
                && previous.created_at == snap.created_at
                && previous.workflow_id == snap.workflow_id
                && previous.root_session_id == snap.root_session_id
                && previous.parent_session_id == snap.parent_session_id
                && previous.updated_at <= snap.updated_at
                && snap.executions.len() >= previous.executions.len()
                && previous
                    .executions
                    .iter()
                    .zip(&snap.executions)
                    .all(|(old, new)| {
                        old == new
                            || (old.status == ExecutionStatus::Running
                                && old.execution_id == new.execution_id
                                && old.step_id == new.step_id
                                && old.node_id == new.node_id
                                && old.attempt == new.attempt
                                && old.started_at == new.started_at
                                && old.input_snapshot == new.input_snapshot)
                    }) =>
        {
            Ok(())
        }
        Err(StoreError::NotFound) => Ok(()),
        Ok(_) => Err(TransitionError::Conflict),
        Err(error) => Err(backend(error)),
    }
}

fn packet_id(
    packet: &HandoverPacket,
    attempt: &Attempt,
    task: &Task,
    snap: &SessionSnapshot,
) -> Result<HandoverId, TransitionError> {
    if let Some(values) = packet.properties.get("deliverables") {
        deliverable::checkpoint_failed(values.as_array().ok_or(TransitionError::InvalidInput)?)?;
    }
    let property = |key| packet.properties.get(key).and_then(Value::as_str);
    let id = HandoverId::new(property("id").ok_or(TransitionError::InvalidInput)?)
        .map_err(|_| TransitionError::InvalidInput)?;
    if property("taskId") != Some(task.id.as_str())
        || property("intentId") != Some(task.intent_id.as_str())
        || property("fromAttemptId") != Some(attempt.id.as_str())
        || property("fromSessionId") != Some(attempt.session_id.as_str())
        || packet.properties.get("generation").and_then(Value::as_u64) != Some(attempt.generation)
        || packet
            .properties
            .get("workflow")
            .and_then(|v| v.get("workflowId"))
            .and_then(Value::as_str)
            != Some(snap.workflow_id.as_str())
        || !packet
            .contract
            .properties
            .get("resumeStepId")
            .and_then(Value::as_str)
            .is_some_and(|step| !step.is_empty())
        || !matches!(
            packet
                .properties
                .get("reason")
                .and_then(|reason| reason.get("kind"))
                .and_then(Value::as_str),
            Some(
                "userInputRequired"
                    | "userPresenceRequired"
                    | "ownerLost"
                    | "inactivity"
                    | "operatorMove"
            )
        )
        || !property("createdAt").is_some_and(|value| DateTime::parse_from_rfc3339(value).is_ok())
        || packet.canonical_digest().map_err(backend)? != packet.digest
        || serde_json::to_vec(packet).map_err(backend)?.len() > PACKET_MAX_BYTES
    {
        return Err(TransitionError::InvalidInput);
    }
    Ok(id)
}

fn cancellation_flags(
    conn: &Connection,
    session_id: &str,
) -> Result<(bool, bool), TransitionError> {
    conn.query_row(
        "SELECT pending,pending_handover FROM work_cancellations WHERE session_id=?1",
        params![session_id],
        |r| {
            Ok((
                r.get::<_, i64>(0).map(|v| v != 0)?,
                r.get::<_, i64>(1).map(|v| v != 0)?,
            ))
        },
    )
    .optional()
    .map(|flags| flags.unwrap_or_default())
    .map_err(backend)
}

type TerminalDecision = Option<(&'static str, DecisionKind)>;

fn disposition(
    task: &Task,
    completion: Option<&CompletionVerdict>,
    guards: &terminal_policy::Guards,
    status: SessionStatus,
) -> (TaskState, TerminalDecision) {
    if guards.hard_limit()
        || (guards.known_violation() && task.guard.on_violation == ViolationAction::Fail)
    {
        return (
            TaskState::Failed,
            Some((
                "stop",
                DecisionKind::Stop {
                    violation: "terminal guard violation".into(),
                },
            )),
        );
    }
    match status {
        SessionStatus::Completed
            if completion == Some(&CompletionVerdict::Satisfied) && guards.is_clear() =>
        {
            (TaskState::Succeeded, Some(("accept", DecisionKind::Accept)))
        }
        SessionStatus::Cancelled => (TaskState::Cancelled, Some(("cancel", DecisionKind::Cancel))),
        SessionStatus::Suspended => (
            TaskState::Waiting,
            Some((
                "handover",
                DecisionKind::Handover {
                    handover_reason: "remote suspension".into(),
                },
            )),
        ),
        _ => (TaskState::NeedsDecision, None),
    }
}

fn read_receipt(
    conn: &Connection,
    id: &str,
    attempt: &Attempt,
) -> Result<Option<Receipt>, TransitionError> {
    let payload: Option<String> = conn
        .query_row(
            "SELECT payload_json FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3",
            params![id, attempt.task_id.as_str(), attempt.session_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(backend)?;
    payload
        .map(|value| serde_json::from_str(&value).map_err(backend))
        .transpose()
}

fn write_evidence(
    conn: &Connection,
    id: &str,
    task_id: &str,
    session_id: &str,
    value: &Value,
) -> Result<(), TransitionError> {
    conn.execute(
        "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
        params![
            id,
            task_id,
            session_id,
            serde_json::to_string(value).map_err(backend)?
        ],
    )
    .map_err(backend)?;
    Ok(())
}

fn save_report_evidence(
    conn: &Connection,
    attempt: &Attempt,
    deliverables: &[Value],
    projection: Option<&projector::Projection>,
) -> Result<(), TransitionError> {
    write_evidence(
        conn,
        &format!("evidence-publication-report-{}", attempt.id),
        attempt.task_id.as_str(),
        &attempt.session_id,
        &json!({"kind":"publication", "deliverables":deliverables}),
    )?;
    for evidence in projection
        .into_iter()
        .flat_map(|item| &item.evidence)
        .filter(|evidence| evidence.kind != "gate")
    {
        write_evidence(
            conn,
            &evidence.id,
            attempt.task_id.as_str(),
            &attempt.session_id,
            &json!({"kind":evidence.kind,"payload":evidence.payload}),
        )?;
    }
    Ok(())
}
