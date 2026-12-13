//! Trusted, durable pre-reconciliation suspension evidence.

use super::*;
use noko_sqlitex::turso::params;

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct Candidate {
    fence: u64,
    credential_digest: String,
    snapshot_digest: String,
    packet: HandoverPacket,
}

fn candidate_id(attempt: &AttemptId) -> String {
    format!("evidence-suspension-candidate-{attempt}")
}

fn snapshot_digest(snapshot: &SessionSnapshot) -> Result<String, TransitionError> {
    let mut value = serde_json::to_value(snapshot).map_err(backend)?;
    value.sort_all_objects();
    let bytes = serde_json::to_vec(&value).map_err(backend)?;
    if bytes.len() > REPORT_MAX_BYTES {
        return Err(TransitionError::InvalidInput);
    }
    Ok(lease::credential_digest(&bytes))
}

/// Atomically stage evidence produced by a trusted host runtime, before report authorization.
///
/// The caller must hold an immediate transaction and must not expose this operation to
/// untrusted report inputs. Staging does not reconcile the attempt or create a handover.
pub fn stage_suspension(tx: &Tx<'_>, input: &ReportInput<'_>) -> Result<(), TransitionError> {
    let packet = input.handover.ok_or(TransitionError::InvalidInput)?;
    if packet.contract.properties.contains_key("continuation") {
        let graph = super::super::handover::authenticated_graph(tx.connection(), packet)
            .map_err(|_| TransitionError::Conflict)?;
        stage_graph_verified_suspension(tx, input, &graph)
    } else {
        stage_suspension_inner(tx, input, None)
    }
}

fn stage_graph_verified_suspension(
    tx: &Tx<'_>,
    input: &ReportInput<'_>,
    graph: &noko_workflow::model::WorkflowGraph,
) -> Result<(), TransitionError> {
    stage_suspension_inner(tx, input, Some(graph))
}

fn stage_suspension_inner(
    tx: &Tx<'_>,
    input: &ReportInput<'_>,
    graph: Option<&noko_workflow::model::WorkflowGraph>,
) -> Result<(), TransitionError> {
    if input.lease_credential.is_empty()
        || input.snapshot.status != SessionStatus::Suspended
        || input.snapshot.updated_at < input.snapshot.created_at
    {
        return Err(TransitionError::InvalidInput);
    }
    let packet = input.handover.ok_or(TransitionError::InvalidInput)?;
    if let Some(graph) = graph {
        let admitted = super::super::handover::authenticated_graph(tx.connection(), packet)
            .map_err(|_| TransitionError::Conflict)?;
        if admitted != *graph
            || packet
                .contract
                .properties
                .get("resumeStepId")
                .and_then(Value::as_str)
                != input
                    .snapshot
                    .current_step_id
                    .as_ref()
                    .map(|id| id.as_str())
        {
            return Err(TransitionError::Conflict);
        }
        crate::handover::continuation::verify_graph(packet, graph)
            .map_err(|_| TransitionError::InvalidInput)?;
        crate::handover::continuation::verify_stage_packet(packet)
            .map_err(|_| TransitionError::InvalidInput)?;
        let (variables, metadata) = crate::handover::continuation::verify(&packet.contract)
            .map_err(|_| TransitionError::InvalidInput)?;
        if variables != input.snapshot.variables || metadata != input.snapshot.metadata {
            return Err(TransitionError::InvalidInput);
        }
    }
    atomic(tx, || {
        let conn = tx.connection();
        let attempt = load_attempt(conn, input.attempt_id.as_str())?;
        let task = load_task(conn, attempt.task_id.as_str())?;
        if packet.contract.properties.contains_key("continuation")
            && packet.contract.guard_policy != serde_json::to_value(&task.guard).map_err(backend)?
        {
            return Err(TransitionError::InvalidInput);
        }
        let credential_digest = lease::credential_digest(input.lease_credential);
        require_live_lease(conn, &attempt, &task, input, &credential_digest)?;
        // Unlike report reconciliation, staging requires an existing runtime session.
        session::load(tx, &input.snapshot.session_id).map_err(backend)?;
        require_snapshot(tx, &task, &attempt, input.snapshot)?;
        let packet_id = packet_id(packet, &attempt, &task, input.snapshot)?;
        let candidate = Candidate {
            fence: input.fence,
            credential_digest,
            snapshot_digest: snapshot_digest(input.snapshot)?,
            packet: packet.clone(),
        };
        let encoded = serde_json::to_string(&candidate).map_err(backend)?;
        if encoded.len() > REPORT_MAX_BYTES {
            return Err(TransitionError::InvalidInput);
        }
        let id = candidate_id(&attempt.id);
        let existing: Option<(String, String, String)> = conn
            .query_row(
                "SELECT task_id,session_id,payload_json FROM work_evidence WHERE id=?1",
                params![&id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            )
            .optional()
            .map_err(backend)?;
        if let Some((task_id, session_id, payload)) = existing {
            let old: Candidate =
                serde_json::from_str(&payload).map_err(|_| TransitionError::Conflict)?;
            let current = session::load(tx, &input.snapshot.session_id).map_err(backend)?;
            return if task_id == task.id.as_str()
                && session_id == attempt.session_id
                && old == candidate
                && current == *input.snapshot
            {
                Ok(())
            } else {
                Err(TransitionError::Conflict)
            };
        }
        let collision: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM work_handovers WHERE id=?1) OR EXISTS(SELECT 1 FROM work_evidence WHERE id LIKE 'evidence-suspension-candidate-%' AND json_extract(payload_json,'$.packet.id')=?1)",
            params![packet_id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend)?;
        if collision {
            return Err(TransitionError::Conflict);
        }
        session::save(tx, input.snapshot).map_err(backend)?;
        conn.execute(
            "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
            params![id, task.id.as_str(), attempt.session_id, encoded],
        )
        .map_err(backend)?;
        Ok(())
    })
}

/// Read only matching, live, durable suspension evidence for a trusted runtime publisher.
/// A missing candidate returns `None`; stale or inconsistent records fail closed.
pub fn read_suspension_candidate(
    tx: &Tx<'_>,
    attempt_id: &AttemptId,
    fence: u64,
    now: DateTime<Utc>,
) -> Result<Option<(SessionSnapshot, HandoverPacket)>, TransitionError> {
    let conn = tx.connection();
    let attempt = load_attempt(conn, attempt_id.as_str())?;
    let row: Option<(String, String, String)> = conn
        .query_row(
            "SELECT task_id,session_id,payload_json FROM work_evidence WHERE id=?1",
            params![candidate_id(attempt_id)],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .optional()
        .map_err(backend)?;
    let Some((task_id, session_id, payload)) = row else {
        return Ok(None);
    };
    if payload.len() > REPORT_MAX_BYTES
        || task_id != attempt.task_id.as_str()
        || session_id != attempt.session_id
    {
        return Err(TransitionError::Conflict);
    }
    let candidate: Candidate =
        serde_json::from_str(&payload).map_err(|_| TransitionError::Conflict)?;
    let task = load_task(conn, attempt.task_id.as_str())?;
    let snapshot_id = noko_session::SessionId::new(&attempt.session_id).map_err(backend)?;
    let snapshot = session::load(tx, &snapshot_id).map_err(backend)?;
    let input = ReportInput {
        attempt_id,
        fence,
        lease_credential: &[],
        snapshot: &snapshot,
        deliverables: &[],
        handover: Some(&candidate.packet),
        now,
    };
    if candidate.fence != fence
        || snapshot.status != SessionStatus::Suspended
        || candidate.snapshot_digest != snapshot_digest(&snapshot)?
    {
        return Err(TransitionError::Conflict);
    }
    require_live_lease(conn, &attempt, &task, &input, &candidate.credential_digest)?;
    require_snapshot(tx, &task, &attempt, &snapshot)?;
    if candidate
        .packet
        .contract
        .properties
        .contains_key("continuation")
        && candidate.packet.contract.guard_policy
            != serde_json::to_value(&task.guard).map_err(backend)?
    {
        return Err(TransitionError::Conflict);
    }
    packet_id(&candidate.packet, &attempt, &task, &snapshot)?;
    if candidate
        .packet
        .contract
        .properties
        .contains_key("continuation")
    {
        crate::handover::continuation::verify_stage_packet(&candidate.packet)
            .map_err(|_| TransitionError::Conflict)?;
        let graph = super::super::handover::authenticated_graph(conn, &candidate.packet)
            .map_err(|_| TransitionError::Conflict)?;
        crate::handover::continuation::verify_graph(&candidate.packet, &graph)
            .map_err(|_| TransitionError::Conflict)?;
        if candidate
            .packet
            .contract
            .properties
            .get("resumeStepId")
            .and_then(Value::as_str)
            != snapshot.current_step_id.as_ref().map(|id| id.as_str())
        {
            return Err(TransitionError::Conflict);
        }
        let (variables, metadata) =
            crate::handover::continuation::verify(&candidate.packet.contract)
                .map_err(|_| TransitionError::Conflict)?;
        if variables != snapshot.variables || metadata != snapshot.metadata {
            return Err(TransitionError::Conflict);
        }
    }
    Ok(Some((snapshot, candidate.packet)))
}

/// Trusted runtime inputs for staging a deferred handover at a drained boundary.
pub struct RequestedSuspensionInput<'a> {
    pub attempt_id: &'a AttemptId,
    pub fence: u64,
    pub lease_credential: &'a [u8],
    pub expected: &'a SessionSnapshot,
    pub suspended: &'a SessionSnapshot,
    pub graph: &'a noko_workflow::model::WorkflowGraph,
    pub now: DateTime<Utc>,
}

/// Build and stage a sealed continuation only for this attempt's deferred request.
/// The caller must hold an immediate transaction, spanning the request check and staging.
pub fn stage_requested_suspension(
    tx: &Tx<'_>,
    input: &RequestedSuspensionInput<'_>,
) -> Result<Option<HandoverPacket>, TransitionError> {
    use crate::handover::{builder, model::HandoverContract};
    use crate::workstore::request::HandoverRequest;

    let conn = tx.connection();
    let attempt = load_attempt(conn, input.attempt_id.as_str())?;
    let task = load_task(conn, attempt.task_id.as_str())?;
    let row: Option<(String, String)> = conn
        .query_row(
            "SELECT id,payload_json FROM work_handover_requests WHERE session_id=?1 AND consumed=0",
            params![&attempt.session_id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(backend)?;
    let Some((id, payload)) = row else {
        return Ok(None);
    };
    let request: HandoverRequest = serde_json::from_str(&payload).map_err(backend)?;
    if request.request_id != id
        || request.task_id != task.id.as_str()
        || request.attempt_id != attempt.id.as_str()
    {
        return Err(TransitionError::Conflict);
    }
    if request.immediate {
        return Ok(None);
    }
    let current = session::load(tx, &input.expected.session_id).map_err(backend)?;
    let mut expected_suspended = input.expected.clone();
    expected_suspended.status = SessionStatus::Suspended;
    expected_suspended.failure_kind = None;
    expected_suspended.updated_at = input.suspended.updated_at;
    if current != *input.expected
        || input.expected.status != SessionStatus::Running
        || expected_suspended != *input.suspended
        || input
            .suspended
            .executions
            .iter()
            .any(|e| e.status == ExecutionStatus::Running)
    {
        return Err(TransitionError::Conflict);
    }
    let step = input
        .suspended
        .current_step_id
        .as_ref()
        .ok_or(TransitionError::Conflict)?;
    let reason = if let Some(envelope) = &request.authored_envelope {
        if !crate::workstore::request::validate_authored_envelope(envelope)
            || envelope.get("resumeStepId").and_then(Value::as_str) != Some(step.as_str())
        {
            return Err(TransitionError::Conflict);
        }
        match envelope.get("reason").and_then(Value::as_str) {
            Some("userInputRequired") => {
                json!({"kind":"userInputRequired", "question":envelope.get("question").ok_or(TransitionError::InvalidInput)?})
            }
            Some("userPresenceRequired") => {
                json!({"kind":"userPresenceRequired", "presence":envelope.get("presence").ok_or(TransitionError::InvalidInput)?})
            }
            _ => return Err(TransitionError::InvalidInput),
        }
    } else {
        json!({"kind":"operatorMove", "message":"Work continuation requested"})
    };
    let remaining = builder::remaining_steps(input.graph, step);
    if remaining.is_empty() {
        return Err(TransitionError::Conflict);
    }
    let variables = input.suspended.variables.clone();
    let metadata = &input.suspended.metadata;
    let classification = crate::handover::continuation::classify(&variables, metadata)
        .map_err(|_| TransitionError::InvalidInput)?;
    let mut contract = HandoverContract {
        guard_policy: serde_json::to_value(&task.guard).map_err(backend)?,
        properties: serde_json::Map::new(),
    };
    contract
        .properties
        .insert("resumeStepId".into(), json!(step));
    contract.properties.insert("variables".into(), variables);
    contract
        .properties
        .insert("metadata".into(), metadata.clone());
    contract
        .properties
        .insert("remainingSteps".into(), json!(remaining));
    contract
        .properties
        .insert("continuation".into(), classification);
    let mut packet = HandoverPacket::new(contract);
    packet.properties = serde_json::from_value(json!({
        "id": format!("handover-{}", request.request_id),
        "taskId": task.id, "intentId": task.intent_id,
        "fromAttemptId": attempt.id, "fromSessionId": attempt.session_id,
        "generation": attempt.generation,
        "createdAt": input.now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
        "reason": reason,
        "workflow": {"workflowId": input.suspended.workflow_id},
    }))
    .map_err(backend)?;
    if let Some(note) = request
        .authored_envelope
        .as_ref()
        .and_then(|value| value.get("progressNote"))
    {
        packet
            .properties
            .insert("progressNote".into(), note.clone());
    }
    let packet = packet.sealed().map_err(backend)?;
    stage_graph_verified_suspension(
        tx,
        &ReportInput {
            attempt_id: input.attempt_id,
            fence: input.fence,
            lease_credential: input.lease_credential,
            snapshot: input.suspended,
            deliverables: &[],
            handover: Some(&packet),
            now: input.now,
        },
        input.graph,
    )?;
    Ok(Some(packet))
}

/// Read a transferred continuation only for its exact live, credentialed successor.
/// The caller must hold a transaction across admission and consumption.
pub fn read_takeover_continuation(
    tx: &Tx<'_>,
    attempt_id: &AttemptId,
    fence: u64,
    lease_credential: &[u8],
    now: DateTime<Utc>,
) -> Result<Option<HandoverPacket>, TransitionError> {
    use crate::attempt::AttemptEntry;
    let conn = tx.connection();
    let attempt = load_attempt(conn, attempt_id.as_str())?;
    let task = load_task(conn, attempt.task_id.as_str())?;
    let authorized = matches!(
        (attempt.state, attempt.launch.as_ref().map(|l| l.phase)),
        (AttemptState::Prepared, Some(LaunchPhase::Authorized))
            | (AttemptState::Running, Some(LaunchPhase::NodeStarted))
    );
    if !authorized
        || task.state != TaskState::Running
        || task.fence != fence
        || attempt.superseded_by_fence.is_some()
        || lease_credential.is_empty()
    {
        return Err(TransitionError::Unauthorized);
    }
    let expires: Option<String> = conn.query_row(
        "SELECT expires_at FROM work_leases WHERE session_id=?1 AND fence=?2 AND state='active' AND credential_digest=?3",
        params![attempt.session_id, num(fence)?, lease::credential_digest(lease_credential)], |row| row.get(0),
    ).optional().map_err(backend)?;
    if expires
        .as_deref()
        .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
        .is_none_or(|expiry| expiry <= now)
    {
        return Err(TransitionError::Unauthorized);
    }
    let AttemptEntry::Takeover {
        from_attempt_id,
        handover_id,
    } = &attempt.entry
    else {
        return Ok(None);
    };
    let lineage = attempt
        .takeover_lineage
        .as_ref()
        .ok_or(TransitionError::Conflict)?;
    if &lineage.from_attempt_id != from_attempt_id || &lineage.handover_id != handover_id {
        return Err(TransitionError::Conflict);
    }
    let source = load_attempt(conn, from_attempt_id.as_str())?;
    let stored = super::super::handover::load_verified(conn, handover_id.as_str())?
        .ok_or(TransitionError::Conflict)?;
    let property = |key| stored.packet.properties.get(key).and_then(Value::as_str);
    if stored.status != "transferred"
        || stored.task_id != task.id.as_str()
        || stored.session_id.as_deref() != Some(source.session_id.as_str())
        || source.task_id != task.id
        || source.state != AttemptState::Reconciled
        || source.superseded_by_fence != Some(fence.saturating_sub(1))
        || source.generation >= attempt.generation
        || property("id") != Some(handover_id.as_str())
        || property("fromAttemptId") != Some(source.id.as_str())
        || property("fromSessionId") != Some(source.session_id.as_str())
        || property("intentId") != Some(task.intent_id.as_str())
        || stored
            .packet
            .properties
            .get("generation")
            .and_then(Value::as_u64)
            != Some(source.generation)
        || stored
            .packet
            .properties
            .get("workflow")
            .and_then(|v| v.get("workflowId"))
            .and_then(Value::as_str)
            != match &task.plan {
                Some(TaskPlan::Workflow { workflow }) => Some(workflow.name.as_str()),
                _ => None,
            }
        || !stored
            .packet
            .contract
            .properties
            .get("resumeStepId")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_empty())
    {
        return Err(TransitionError::Conflict);
    }
    // A retry may skip generations consumed by snapshotless failed takeovers.
    // Every intervening generation must have durable release evidence.
    let intervening_released: bool = conn.query_row(
        "SELECT NOT EXISTS(SELECT 1 FROM work_attempts a WHERE a.task_id=?1 AND a.generation>?2 AND a.generation<?3 AND (a.state!='reconciled' OR NOT EXISTS(SELECT 1 FROM work_evidence e WHERE e.id='evidence-takeover-release-'||a.attempt_id AND e.task_id=a.task_id AND e.session_id=a.session_id)))",
        params![task.id.as_str(), num(source.generation)?, num(attempt.generation)?],
        |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !intervening_released {
        return Err(TransitionError::Conflict);
    }
    // A durable suspended snapshot without a current step is a generic handover,
    // not a resumable workflow boundary. Never restore its caller-supplied state.
    let source_id = noko_session::SessionId::new(&source.session_id).map_err(backend)?;
    let snapshot = session::load(tx, &source_id).map_err(|_| TransitionError::Conflict)?;
    if snapshot.status != SessionStatus::Suspended {
        return Err(TransitionError::Conflict);
    }
    if snapshot.current_step_id.is_none()
        && !stored
            .packet
            .contract
            .properties
            .contains_key("continuation")
    {
        return Ok(None);
    }
    let mut packet = stored.packet.clone();
    packet.sinks.clear();
    crate::handover::continuation::verify_stage_packet(&packet)
        .map_err(|_| TransitionError::Conflict)?;
    if packet.contract.properties.contains_key("continuation")
        && packet.contract.guard_policy != serde_json::to_value(&task.guard).map_err(backend)?
    {
        return Err(TransitionError::Conflict);
    }
    crate::handover::continuation::verify(&stored.packet.contract)
        .map_err(|_| TransitionError::Conflict)?;
    let graph = super::super::handover::authenticated_graph(conn, &packet)
        .map_err(|_| TransitionError::Conflict)?;
    crate::handover::continuation::verify_graph(&packet, &graph)
        .map_err(|_| TransitionError::Conflict)?;
    let (variables, metadata) = crate::handover::continuation::verify(&packet.contract)
        .map_err(|_| TransitionError::Conflict)?;
    if snapshot.status != SessionStatus::Suspended
        || snapshot.current_step_id.as_ref().map(|step| step.as_str())
            != packet
                .contract
                .properties
                .get("resumeStepId")
                .and_then(Value::as_str)
        || snapshot.variables != variables
        || snapshot.metadata != metadata
    {
        return Err(TransitionError::Conflict);
    }
    Ok(Some(stored.packet))
}
