//! Durable handover request admission.
use chrono::{DateTime, Utc};
use noko_store_sqlite::Tx;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::path::Path;

use super::cancel::{self, CancellationKind};
use super::transition::{TransitionError, load_attempt, load_task};
use crate::{
    enums::{AttemptState, LaunchPhase, TaskState},
    error::WorkStoreError,
    model::TaskPlan,
    task::HandoverSinkKind,
};

/// Persisted request for one running attempt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoverRequest {
    pub request_id: String,
    pub task_id: String,
    pub attempt_id: String,
    pub reason: String,
    pub immediate: bool,
    pub target: Option<String>,
    pub sinks: Vec<HandoverSinkKind>,
    pub requested_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authored_envelope: Option<serde_json::Value>,
}

/// Inputs for a new request; the ID and clock come from the caller.
pub struct RequestInput<'a> {
    pub request_id: &'a str,
    pub task_id: &'a str,
    pub reason: &'a str,
    pub immediate: bool,
    pub target: Option<&'a str>,
    pub sinks: &'a [HandoverSinkKind],
    pub requested_at: DateTime<Utc>,
}

/// Identity and clock supplied by the trusted runtime owning a live attempt.
pub struct CancellationAdmission<'a> {
    pub request_id: &'a str,
    pub task_id: &'a str,
    pub attempt_id: &'a str,
    pub session_id: &'a str,
    pub host_id: &'a str,
    pub fence: u64,
    pub now: DateTime<Utc>,
}

/// Read committed immediate cancellation intent for a trusted runtime.
///
/// This is a point-in-time admission, not a delivery receipt or acknowledgement.
/// The runtime must serialize this read and the actual signal with retirement and
/// terminal settlement of the same registered attempt. It must release the SQLite
/// read transaction before signaling, and settle only from actual runtime evidence.
pub fn committed_immediate_cancellation(
    root: &Path,
    input: CancellationAdmission<'_>,
) -> Result<Option<HandoverRequest>, TransitionError> {
    let Some(db) = super::open_read_only(root)? else {
        return Ok(None);
    };
    let transaction = db
        .connection()
        .unchecked_transaction()
        .map_err(transition_backend)?;
    let tx = Tx::new(&transaction);
    let conn = tx.connection();
    let task = load_task(conn, input.task_id)?;
    let attempt = load_attempt(conn, input.attempt_id)?;
    if task.state != TaskState::Running
        || task.fence != input.fence
        || attempt.task_id != task.id
        || attempt.session_id != input.session_id
        || attempt.state != AttemptState::Running
        || attempt.launch.as_ref().map(|launch| launch.phase) != Some(LaunchPhase::NodeStarted)
        || attempt.superseded_by_fence.is_some()
    {
        return Ok(None);
    }
    let session_id = noko_session::SessionId::new(input.session_id).map_err(transition_backend)?;
    let snapshot = match noko_store_sqlite::session::load(&tx, &session_id) {
        Ok(snapshot) => snapshot,
        Err(noko_session::store::StoreError::NotFound) => return Ok(None),
        Err(error) => return Err(transition_backend(error)),
    };
    let workflow_name = match &task.plan {
        Some(TaskPlan::Workflow { workflow }) => &workflow.name,
        Some(TaskPlan::TemporaryWorkflow { temporary_workflow }) => &temporary_workflow.name,
        None => return Ok(None),
    };
    if snapshot.session_id != session_id
        || snapshot.root_session_id != session_id
        || snapshot.parent_session_id.is_some()
        || snapshot.workflow_id.as_str() != workflow_name
        || snapshot.status != noko_session::model::SessionStatus::Running
    {
        return Ok(None);
    }
    let fence = i64::try_from(input.fence).map_err(transition_backend)?;
    let expiry: Option<String> = conn.query_row(
        "SELECT expires_at FROM work_leases WHERE session_id=?1 AND fence=?2 AND state='active'",
        params![input.session_id, fence], |row| row.get(0),
    ).optional().map_err(transition_backend)?;
    let Some(expiry) = expiry else {
        return Ok(None);
    };
    if DateTime::parse_from_rfc3339(&expiry)
        .map_err(transition_backend)?
        .to_utc()
        <= input.now
    {
        return Ok(None);
    }
    let placement: Option<String> = conn
        .query_row(
            "SELECT payload_json FROM work_evidence WHERE id=?1 AND task_id=?2 AND session_id=?3",
            params![
                format!("evidence-placement-{}", input.attempt_id),
                input.task_id,
                input.session_id
            ],
            |row| row.get(0),
        )
        .optional()
        .map_err(transition_backend)?;
    let Some(placement) = placement else {
        return Ok(None);
    };
    let placement: serde_json::Value =
        serde_json::from_str(&placement).map_err(transition_backend)?;
    if placement.get("kind").and_then(|v| v.as_str()) != Some("placement")
        || placement.get("hostId").and_then(|v| v.as_str()) != Some(input.host_id)
        || input.host_id.is_empty()
    {
        return Ok(None);
    }
    let payload: Option<String> = conn.query_row(
        "SELECT r.payload_json FROM work_handover_requests r JOIN work_cancellations c ON c.session_id=r.session_id WHERE r.id=?1 AND r.session_id=?2 AND r.consumed=0 AND c.pending=1 AND c.pending_handover=1 AND c.cancellation_kind='handover'",
        params![input.request_id, input.session_id], |row| row.get(0),
    ).optional().map_err(transition_backend)?;
    let Some(payload) = payload else {
        return Ok(None);
    };
    let request: HandoverRequest = serde_json::from_str(&payload).map_err(transition_backend)?;
    if request.request_id != input.request_id
        || request.task_id != input.task_id
        || request.attempt_id != input.attempt_id
        || !request.immediate
    {
        return Ok(None);
    }
    transaction.commit().map_err(transition_backend)?;
    Ok(Some(request))
}

fn transition_backend(error: impl std::fmt::Display) -> TransitionError {
    WorkStoreError::Backend(error.to_string()).into()
}

/// Record one request per running attempt; replay returns the original request.
/// The caller owns the immediate transaction. An immediate request also sets
/// the existing cancellation flags; a deferred request waits for a step boundary.
/// The savepoint prevents partial writes if the caller commits after an error.
pub fn request(tx: &Tx<'_>, input: RequestInput<'_>) -> Result<HandoverRequest, WorkStoreError> {
    if input.request_id.is_empty() || input.task_id.is_empty() {
        return Err(WorkStoreError::Backend(
            "request and task identifiers must not be empty".into(),
        ));
    }
    let conn = tx.connection();
    let attempt: Option<(String, String)> = conn.query_row(
        "SELECT session_id,attempt_id FROM work_attempts WHERE task_id=?1 AND state='running' ORDER BY generation DESC,attempt_id DESC LIMIT 1",
        [input.task_id], |row| Ok((row.get(0)?,row.get(1)?)),
    ).optional().map_err(backend)?;
    let (session_id, attempt_id) = attempt.ok_or_else(|| {
        WorkStoreError::Backend("handover request requires a running attempt".into())
    })?;
    let existing: Option<String> = conn
        .query_row(
            "SELECT payload_json FROM work_handover_requests WHERE session_id=?1 AND consumed=0",
            [&session_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(backend)?;
    if let Some(existing) = existing {
        let record: HandoverRequest = serde_json::from_str(&existing).map_err(backend)?;
        if record.task_id != input.task_id || record.attempt_id != attempt_id {
            return Err(WorkStoreError::Backend(
                "inconsistent handover request".into(),
            ));
        }
        return Ok(record);
    }
    let mut sinks = input.sinks.to_vec();
    sinks.sort_by_key(|sink| match sink {
        HandoverSinkKind::Command => "command",
        HandoverSinkKind::File => "file",
        HandoverSinkKind::GitRef => "gitRef",
        HandoverSinkKind::Store => "store",
    });
    sinks.dedup();
    let record = HandoverRequest {
        request_id: input.request_id.into(),
        task_id: input.task_id.into(),
        attempt_id,
        reason: input.reason.into(),
        immediate: input.immediate,
        target: input.target.map(str::to_owned),
        sinks,
        requested_at: input.requested_at,
        authored_envelope: None,
    };
    let payload = serde_json::to_string(&record).map_err(backend)?;
    conn.execute_batch("SAVEPOINT noko_work_handover_request")
        .map_err(backend)?;
    let result = (|| {
        conn.execute("INSERT INTO work_handover_requests(id,session_id,consumed,payload_json) VALUES(?1,?2,0,?3)", params![record.request_id,session_id,payload]).map_err(backend)?;
        if record.immediate {
            cancel::request(tx, &session_id, CancellationKind::Handover)?;
        }
        Ok(record)
    })();
    match result {
        Ok(record) => {
            conn.execute_batch("RELEASE noko_work_handover_request")
                .map_err(backend)?;
            Ok(record)
        }
        Err(error) => {
            conn.execute_batch(
                "ROLLBACK TO noko_work_handover_request; RELEASE noko_work_handover_request",
            )
            .map_err(backend)?;
            Err(error)
        }
    }
}

/// Retire the unconsumed request of a session whose root failed or was
/// cancelled, so no consumer acts on an orphaned request. Returns the number of
/// rows retired; the caller owns the transaction (D-P11-XWF-R4-ACCEPT).
pub fn cancel_pending_for_session(tx: &Tx<'_>, session_id: &str) -> Result<usize, WorkStoreError> {
    tx.connection()
        .execute(
            "UPDATE work_handover_requests SET consumed=1,payload_json=json_set(payload_json,'$.cancelled',json('true')) WHERE session_id=?1 AND consumed=0",
            [session_id],
        )
        .map_err(backend)
}

fn backend(error: impl std::fmt::Display) -> WorkStoreError {
    WorkStoreError::Backend(error.to_string())
}

/// Attach a validated authored envelope only to a newly admitted request.
/// An existing pending request always wins, preserving the Work idempotency contract.
pub fn request_authored(
    tx: &Tx<'_>,
    input: RequestInput<'_>,
    envelope: serde_json::Value,
) -> Result<HandoverRequest, WorkStoreError> {
    if !validate_authored_envelope(&envelope) {
        return Err(WorkStoreError::Backend(
            "invalid authored handover envelope".into(),
        ));
    }
    let id = input.request_id.to_owned();
    let mut record = request(tx, input)?;
    if record.request_id == id {
        record.authored_envelope = Some(envelope);
        tx.connection()
            .execute(
                "UPDATE work_handover_requests SET payload_json=?1 WHERE id=?2 AND consumed=0",
                params![serde_json::to_string(&record).map_err(backend)?, id],
            )
            .map_err(backend)?;
    }
    Ok(record)
}

/// Validate the restricted workflow-authored handover envelope.
pub fn validate_authored_envelope(value: &serde_json::Value) -> bool {
    let Some(o) = value.as_object() else {
        return false;
    };
    if o.keys().any(|k| {
        ![
            "reason",
            "question",
            "presence",
            "progressNote",
            "resumeStepId",
        ]
        .contains(&k.as_str())
    }) {
        return false;
    }
    if !o
        .get("resumeStepId")
        .and_then(|v| v.as_str())
        .is_some_and(|v| !v.trim().is_empty())
    {
        return false;
    }
    if o.get("progressNote")
        .is_some_and(|v| v.as_str().is_none_or(|s| s.len() > 8192))
    {
        return false;
    }
    if let Some(question) = o.get("question") {
        let Some(q) = question.as_object() else {
            return false;
        };
        if !["id", "text"].iter().all(|k| {
            q.get(*k)
                .and_then(|v| v.as_str())
                .is_some_and(|s| !s.trim().is_empty())
        }) {
            return false;
        }
        if q.get("options").is_some_and(|v| {
            !v.as_array().is_some_and(|a| {
                a.iter().all(|v| {
                    v.as_object().is_some_and(|x| {
                        x.get("id").and_then(|v| v.as_str()).is_some()
                            && x.get("label").and_then(|v| v.as_str()).is_some()
                            && x.get("description").is_none_or(|v| v.is_string())
                    })
                })
            })
        }) {
            return false;
        }
        if ["answerSchema", "defaultAnswer"]
            .iter()
            .any(|k| q.get(*k).is_some_and(|v| !v.is_object()))
            || q.get("impact").is_some_and(|v| !v.is_string())
        {
            return false;
        }
    }
    if let Some(presence) = o.get("presence") {
        let Some(p) = presence.as_object() else {
            return false;
        };
        if !p.get("instructions").is_some_and(|v| v.is_string())
            || !p.get("traits").and_then(|v| v.as_array()).is_some_and(|a| {
                a.iter().all(|v| {
                    v.as_str().is_some_and(|s| {
                        [
                            "userReachable",
                            "interactive",
                            "tccApproved",
                            "hardwareKey",
                            "gui",
                        ]
                        .contains(&s)
                    })
                })
            })
        {
            return false;
        }
    }
    match o.get("reason").and_then(|v| v.as_str()) {
        Some("userInputRequired") => o.get("question").is_some(),
        Some("userPresenceRequired") => o
            .get("presence")
            .and_then(|v| v.get("traits"))
            .and_then(|v| v.as_array())
            .is_some_and(|v| !v.is_empty()),
        _ => false,
    }
}

#[cfg(test)]
mod authored_tests {
    use super::validate_authored_envelope;
    use serde_json::json;

    #[test]
    fn only_valid_authorized_envelopes_are_admitted() {
        assert!(validate_authored_envelope(
            &json!({"reason":"userInputRequired","question":{"id":"q","text":"Choose"},"resumeStepId":"next"})
        ));
        assert!(validate_authored_envelope(
            &json!({"reason":"userPresenceRequired","presence":{"traits":["interactive"],"instructions":"Attend"},"resumeStepId":"next"})
        ));
        for value in [
            json!({"reason":"operatorMove","resumeStepId":"next"}),
            json!({"reason":"userInputRequired","question":{"id":"q","text":""},"resumeStepId":"next"}),
            json!({"reason":"userPresenceRequired","presence":{"traits":["unknown"],"instructions":""},"resumeStepId":"next"}),
            json!({"reason":"userPresenceRequired","presence":{"traits":["interactive"],"instructions":""}}),
        ] {
            assert!(!validate_authored_envelope(&value));
        }
    }
}
