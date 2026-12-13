//! Reserve one authorized remote successor to a verified handover.

mod release;
pub use release::{ReleaseInput, release_snapshotless};

use chrono::{DateTime, TimeDelta, Utc};
use noko_session::model::SessionId;
use noko_sqlitex::turso::{Connection, OptionalExtension, params};
use noko_store_sqlite::Tx;
use serde_json::{Value, json};

use super::{TransitionError, deliverable, handover, lease, transition::*};
use crate::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata, TakeoverLineage},
    enums::{AttemptState, LaunchPhase, TaskState},
    ids::{AttemptId, DecisionId, HandoverId, TaskId},
    model::TaskPlan,
    records::{Decision, DecisionKind, DecisionProducer, TakeoverPlacement},
    task::Task,
};

/// Host-supplied placement and fresh credential for a remote attempt.
pub struct TakeoverInput<'a> {
    pub task_id: &'a TaskId,
    pub handover_id: &'a HandoverId,
    pub attempt_id: &'a AttemptId,
    pub session_id: &'a str,
    pub decision_id: &'a DecisionId,
    pub host_id: &'a str,
    pub traits: &'a [String],
    pub backend: Option<&'a str>,
    pub model: Option<&'a str>,
    pub lease_credential: &'a [u8],
    pub now: DateTime<Utc>,
}

/// The durable reservation. The caller returns its credential only after commit.
#[derive(Debug)]
pub struct TakeoverReservation {
    pub attempt: Attempt,
    pub fence: u64,
    pub expires_at: DateTime<Utc>,
    pub heartbeat_ms: u64,
    pub handover: handover::StoredHandover,
    pub answer: Option<Decision>,
}

/// Reserve and authorize a successor in a caller-owned immediate transaction.
pub fn reserve(
    tx: &Tx<'_>,
    input: TakeoverInput<'_>,
) -> Result<TakeoverReservation, TransitionError> {
    if input.host_id.trim().is_empty()
        || input.lease_credential.len() < 32
        || SessionId::new(input.session_id.to_owned()).is_err()
    {
        return Err(TransitionError::InvalidInput);
    }
    atomic(tx, || reserve_inner(tx.connection(), input))
}

fn reserve_inner(
    conn: &Connection,
    input: TakeoverInput<'_>,
) -> Result<TakeoverReservation, TransitionError> {
    let mut task = load_task(conn, input.task_id.as_str())?;
    if !matches!(task.state, TaskState::Waiting | TaskState::Scheduled) {
        return Err(TransitionError::Conflict);
    }
    let Some(TaskPlan::Workflow { workflow }) = &task.plan else {
        return Err(TransitionError::Conflict);
    };
    let handover = handover::load_verified(conn, input.handover_id.as_str())?
        .filter(|packet| packet.task_id == task.id.as_str())
        .ok_or(TransitionError::NotFound)?;
    let latest: String = conn.query_row(
        "SELECT id FROM work_handovers WHERE task_id=?1 ORDER BY json_extract(payload_json,'$.createdAt') DESC,id DESC LIMIT 1",
        params![task.id.as_str()], |r| r.get(0),
    ).map_err(backend)?;
    let properties = &handover.packet.properties;
    if let Some(value) = properties.get("deliverables") {
        let records = value.as_array().ok_or(TransitionError::Conflict)?;
        if deliverable::checkpoint_failed(records).map_err(|_| TransitionError::Conflict)? {
            return Err(crate::error::WorkStoreError::CheckpointFailed.into());
        }
    }

    let source_id = properties
        .get("fromAttemptId")
        .and_then(Value::as_str)
        .ok_or(TransitionError::Conflict)?;
    let source = load_attempt(conn, source_id)?;
    if latest != input.handover_id.as_str()
        || handover.status != "sealed"
        || properties.get("id").and_then(Value::as_str) != Some(input.handover_id.as_str())
        || properties.get("taskId").and_then(Value::as_str) != Some(task.id.as_str())
        || properties.get("intentId").and_then(Value::as_str) != Some(task.intent_id.as_str())
        || properties.get("fromSessionId").and_then(Value::as_str)
            != Some(source.session_id.as_str())
        || handover.session_id.as_deref() != Some(source.session_id.as_str())
        || properties.get("generation").and_then(Value::as_u64) != Some(source.generation)
        || properties
            .get("workflow")
            .and_then(|value| value.get("workflowId"))
            .and_then(Value::as_str)
            != Some(workflow.name.as_str())
        || !handover
            .packet
            .contract
            .properties
            .get("resumeStepId")
            .and_then(Value::as_str)
            .is_some_and(|step| !step.is_empty())
        || source.task_id != task.id
        || source.state != AttemptState::Reconciled
        || source.superseded_by_fence != Some(task.fence)
    {
        return Err(TransitionError::Conflict);
    }
    let source_current: bool = conn.query_row(
        "SELECT NOT EXISTS(SELECT 1 FROM work_attempts WHERE task_id=?1 AND ((generation>=?2 AND session_id<>?3 AND NOT EXISTS (SELECT 1 FROM work_evidence e WHERE e.id='evidence-takeover-release-'||work_attempts.attempt_id)) OR state IN ('prepared','running'))) AND NOT EXISTS(SELECT 1 FROM work_leases WHERE session_id=?3 AND state='active')",
        params![task.id.as_str(), num(source.generation)?, source.session_id], |r| r.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !source_current {
        return Err(TransitionError::Conflict);
    }
    if let Some(max_attempts) = task
        .guard
        .budget
        .as_ref()
        .and_then(|budget| budget.max_attempts)
    {
        let used: i64 = conn
            .query_row(
                "SELECT count(*) FROM work_attempts WHERE task_id=?1",
                params![task.id.as_str()],
                |row| row.get(0),
            )
            .map_err(backend)?;
        if u64::try_from(used).map_err(backend)? >= max_attempts {
            return Err(TransitionError::Conflict);
        }
    }
    let answer = reason_admission(conn, &handover, &source, &input)?;
    consume_pending(conn, &input, &task, &source, &handover, answer.as_ref())?;
    let policy = task.guard.lease.clone().unwrap_or_default();
    let ttl = i64::try_from(policy.ttl_ms)
        .ok()
        .and_then(TimeDelta::try_milliseconds)
        .filter(|duration| *duration > TimeDelta::zero())
        .ok_or(TransitionError::Conflict)?;
    let expires_at = input
        .now
        .checked_add_signed(ttl)
        .ok_or(TransitionError::Conflict)?;
    if policy.heartbeat_ms == 0 || policy.heartbeat_ms >= policy.ttl_ms {
        return Err(TransitionError::Conflict);
    }

    let fence = advance(task.fence)?;
    let max_generation: i64 = conn
        .query_row(
            "SELECT max(generation) FROM work_attempts WHERE task_id=?1",
            params![task.id.as_str()],
            |row| row.get(0),
        )
        .map_err(backend)?;
    let generation = advance(u64::try_from(max_generation).map_err(backend)?)?;
    let attempt = Attempt {
        id: input.attempt_id.clone(),
        task_id: task.id.clone(),
        generation,
        session_id: input.session_id.into(),
        entry: AttemptEntry::Takeover {
            from_attempt_id: source.id.clone(),
            handover_id: input.handover_id.clone(),
        },
        lineage: None,
        isolation: None,
        state: AttemptState::Prepared,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::Authorized,
            token_digest: String::new(),
            reserved_at: input.now,
            authorized_at: Some(input.now),
            node_started_at: None,
            updated_at: input.now,
        }),
        judged_attempt_id: None,
        takeover_lineage: Some(TakeoverLineage {
            from_attempt_id: source.id,
            handover_id: input.handover_id.clone(),
            hops: advance(source.takeover_lineage.map_or(0, |lineage| lineage.hops))?,
        }),
        superseded_by_fence: None,
    };
    let decision = Decision {
        id: input.decision_id.clone(),
        task_id: task.id.clone(),
        attempt_id: Some(attempt.id.clone()),
        producer: DecisionProducer::Human,
        kind: DecisionKind::Takeover {
            handover_id: input.handover_id.clone(),
            placement: TakeoverPlacement::Worker {
                host_id: input.host_id.into(),
            },
        },
        reason: "remote takeover".into(),
        caused_by: Vec::new(),
        created_at: input.now,
    };
    let changed = conn.execute(
        "UPDATE work_handovers SET status='transferred' WHERE id=?1 AND status='sealed' AND digest=?2",
        params![input.handover_id.as_str(), handover.packet.digest],
    ).map_err(backend)?;
    require_one(changed)?;
    conn.execute(
        "INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,authorized_at,payload_json) VALUES(?1,?2,?3,'prepared',?4,'authorized',?5,?6)",
        params![attempt.session_id,attempt.id.as_str(),task.id.as_str(),num(attempt.generation)?,input.now.to_rfc3339(),serde_json::to_string(&attempt).map_err(backend)?],
    ).map_err(backend)?;
    conn.execute(
        "INSERT INTO work_leases(session_id,fence,state,credential_digest,expires_at) VALUES(?1,?2,'active',?3,?4)",
        params![attempt.session_id,num(fence)?,lease::credential_digest(input.lease_credential),expires_at.to_rfc3339()],
    ).map_err(backend)?;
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
    let placement = json!({"kind":"placement", "hostId":input.host_id,"traits":input.traits,"backend":input.backend,"model":input.model,"priorTaskState":task.state});
    conn.execute(
        "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,?4)",
        params![
            format!("evidence-placement-{}", attempt.id),
            task.id.as_str(),
            attempt.session_id,
            placement.to_string()
        ],
    )
    .map_err(backend)?;
    let (version, prior_fence) = (task.version, task.fence);
    task.version = advance(version)?;
    task.fence = fence;
    task.state = TaskState::Running;
    update_task(conn, &task, version, prior_fence)?;
    Ok(TakeoverReservation {
        attempt,
        fence,
        expires_at,
        heartbeat_ms: policy.heartbeat_ms,
        handover,
        answer,
    })
}

fn reason_admission(
    conn: &Connection,
    packet: &handover::StoredHandover,
    source: &Attempt,
    input: &TakeoverInput<'_>,
) -> Result<Option<Decision>, TransitionError> {
    let reason = packet
        .packet
        .properties
        .get("reason")
        .ok_or(TransitionError::Conflict)?;
    match reason.get("kind").and_then(Value::as_str) {
        Some("userInputRequired") => {
            let question = reason
                .pointer("/question/id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or(TransitionError::Conflict)?;
            let mut stmt = conn.prepare("SELECT id,payload_json FROM work_decisions WHERE task_id=?1 AND session_id=?2 ORDER BY rowid DESC").map_err(backend)?;
            let rows = stmt
                .query_map(params![input.task_id.as_str(), source.session_id], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })
                .map_err(backend)?;
            for row in rows {
                let (id, payload) = row.map_err(backend)?;
                let decision: Decision = serde_json::from_str(&payload).map_err(backend)?;
                if decision.id.as_str() == id
                    && &decision.task_id == input.task_id
                    && decision
                        .attempt_id
                        .as_ref()
                        .is_none_or(|id| *id == source.id)
                    && matches!(&decision.kind, DecisionKind::Answer { handover_id, question_id, .. } if handover_id == input.handover_id && question_id == question)
                {
                    return Ok(Some(decision));
                }
            }
            Ok(None)
        }
        Some("userPresenceRequired") => {
            let required: Vec<String> = serde_json::from_value(
                reason
                    .pointer("/presence/traits")
                    .cloned()
                    .ok_or(TransitionError::Conflict)?,
            )
            .map_err(backend)?;
            if !required
                .iter()
                .all(|trait_name| input.traits.contains(trait_name))
            {
                return Err(TransitionError::Conflict);
            }
            Ok(None)
        }
        Some("ownerLost" | "inactivity" | "operatorMove") => Ok(None),
        _ => Err(TransitionError::Conflict),
    }
}

fn consume_pending(
    conn: &Connection,
    input: &TakeoverInput<'_>,
    task: &Task,
    source: &Attempt,
    handover: &handover::StoredHandover,
    answer: Option<&Decision>,
) -> Result<(), TransitionError> {
    let row: Option<(String, String)> = conn
        .query_row(
            "SELECT id,payload_json FROM work_pending_reservations WHERE task_id=?1 AND consumed=0",
            params![input.task_id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(backend)?;
    let Some((id, payload)) = row else {
        if answer.is_some() {
            return Err(TransitionError::Conflict);
        }
        if handover
            .packet
            .properties
            .get("reason")
            .and_then(|reason| reason.get("kind"))
            .and_then(Value::as_str)
            == Some("userInputRequired")
        {
            return Err(crate::error::WorkStoreError::UnansweredQuestions.into());
        }
        return Ok(());
    };
    let value: Value = serde_json::from_str(&payload).map_err(backend)?;
    if value.get("kind").and_then(Value::as_str) != Some("takeover")
        || value.get("handoverId").and_then(Value::as_str) != Some(input.handover_id.as_str())
        || task.state != TaskState::Scheduled
        || value.get("decisionId").and_then(Value::as_str) != answer.map(|d| d.id.as_str())
        || value.get("decisionId").is_some() != answer.is_some()
    {
        return Err(TransitionError::Conflict);
    }
    let decision = answer.ok_or(TransitionError::Conflict)?;
    let identity: Option<(String, Option<String>)> = conn
        .query_row(
            "SELECT task_id,session_id FROM work_decisions WHERE id=?1",
            params![decision.id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(backend)?;
    if identity
        .as_ref()
        .map(|(task_id, session_id)| (task_id.as_str(), session_id.as_deref()))
        != Some((task.id.as_str(), Some(source.session_id.as_str())))
    {
        return Err(TransitionError::Conflict);
    }
    let binding_keys = [
        "fromAttemptId",
        "fromSessionId",
        "handoverDigest",
        "scheduledVersion",
    ];
    if binding_keys.iter().all(|key| value.get(*key).is_none()) {
        let latest: Option<String> = conn
            .query_row(
                "SELECT d.id FROM work_decisions d WHERE d.task_id=?1 AND NOT EXISTS (SELECT 1 FROM work_evidence e JOIN work_attempts a ON a.session_id=d.session_id WHERE e.id='evidence-takeover-release-'||a.attempt_id) ORDER BY d.rowid DESC LIMIT 1",
                params![task.id.as_str()],
                |r| r.get(0),
            )
            .optional()
            .map_err(backend)?;
        if latest.as_deref() != Some(decision.id.as_str()) {
            return Err(TransitionError::Conflict);
        }
    } else if value.get("fromAttemptId").and_then(Value::as_str) != Some(source.id.as_str())
        || value.get("fromSessionId").and_then(Value::as_str) != Some(source.session_id.as_str())
        || value.get("handoverDigest").and_then(Value::as_str)
            != Some(handover.packet.digest.as_str())
        || value.get("scheduledVersion").and_then(Value::as_u64) != Some(task.version)
    {
        return Err(TransitionError::Conflict);
    }
    require_one(
        conn.execute(
            "UPDATE work_pending_reservations SET consumed=1 WHERE id=?1 AND consumed=0",
            params![&id],
        )
        .map_err(backend)?,
    )
}
