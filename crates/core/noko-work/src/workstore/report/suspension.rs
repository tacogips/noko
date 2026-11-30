//! Trusted, durable pre-reconciliation suspension evidence.

use super::*;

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
    if input.lease_credential.is_empty()
        || input.snapshot.status != SessionStatus::Suspended
        || input.snapshot.updated_at < input.snapshot.created_at
    {
        return Err(TransitionError::InvalidInput);
    }
    let packet = input.handover.ok_or(TransitionError::InvalidInput)?;
    atomic(tx, || {
        let conn = tx.connection();
        let attempt = load_attempt(conn, input.attempt_id.as_str())?;
        let task = load_task(conn, attempt.task_id.as_str())?;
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
                [&id],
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
            "SELECT EXISTS(SELECT 1 FROM work_handovers WHERE id=?1 UNION ALL SELECT 1 FROM work_evidence WHERE id LIKE 'evidence-suspension-candidate-%' AND json_extract(payload_json,'$.packet.id')=?1)",
            [packet_id.as_str()], |row| row.get(0),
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
            [candidate_id(attempt_id)],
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
    packet_id(&candidate.packet, &attempt, &task, &snapshot)?;
    Ok(Some((snapshot, candidate.packet)))
}
