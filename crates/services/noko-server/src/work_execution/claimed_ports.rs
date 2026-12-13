//! Transactional host ports for admitting work without the in-process queue.
use super::{ClaimedWorkAttempt, WorkAdmissionError, takeover};
use noko_clock::InstantUtc;
use noko_graphql::handover::HandoverRuntimeBinding;
use noko_session::StoreError;
use noko_sqlitex::turso::params;
use noko_store_sqlite::{SqliteStore, Tx};
use noko_work::workstore::start::{StartInput, reserve_and_admit};
use zeroize::Zeroizing;

/// Admit the first Start using the same durable checks as the launcher.
pub fn admit_start(
    store: &SqliteStore,
    input: StartInput<'_>,
) -> Result<ClaimedWorkAttempt, WorkAdmissionError> {
    Ok(store.immediate_transaction(|tx| admit_in(tx, &input, input.expected_version, false))?)
}

pub(super) fn admit_in(
    tx: &Tx<'_>,
    input: &StartInput<'_>,
    version: u64,
    repeat: bool,
) -> Result<ClaimedWorkAttempt, StoreError> {
    let attempt = reserve_and_admit(
        tx,
        StartInput {
            task_id: input.task_id,
            expected_version: version,
            attempt_id: input.attempt_id,
            decision_id: input.decision_id,
            snapshot: input.snapshot,
            workflow_evidence: input.workflow_evidence,
            owner: input.owner,
            local_host: input.local_host,
            workers: input.workers,
            requirements: input.requirements,
            placement_maximum_age_ms: input.placement_maximum_age_ms,
            claim_generation: input.claim_generation,
            launch_token: input.launch_token,
            lease_credential: input.lease_credential,
            now: input.now,
        },
    )
    .map_err(|error| StoreError::Backend(format!("work admission: {error}")))?;
    if (!repeat
        && (attempt.generation != 1 || attempt.entry != noko_work::attempt::AttemptEntry::Start))
        || (repeat
            && (attempt.generation <= 1
                || attempt.entry
                    != (noko_work::attempt::AttemptEntry::RerunFromStep { step_id: None })))
    {
        return Err(StoreError::Backend("only first Start is supported".into()));
    }
    let (fence, host_id): (i64, String) = tx.connection().query_row(
        "SELECT json_extract(admission_json, '$.fence'), json_extract(admission_json, '$.hostId') FROM workflow_execution_admissions WHERE session_id=?1",
        params![input.snapshot.session_id.as_str()], |row| Ok((row.get(0)?, row.get(1)?)),
    ).map_err(|error| StoreError::Backend(format!("work admission evidence: {error}")))?;
    Ok(ClaimedWorkAttempt {
        workflow_name: input.snapshot.workflow_id.as_str().to_owned(),
        binding: HandoverRuntimeBinding {
            task_id: input.task_id.as_str().to_owned(),
            attempt_id: input.attempt_id.as_str().to_owned(),
            session_id: input.snapshot.session_id.as_str().to_owned(),
            fence: u64::try_from(fence)
                .map_err(|_| StoreError::Backend("invalid work fence".into()))?,
            host_id,
        },
        owner: input.owner.to_owned(),
        generation: input.claim_generation.to_owned(),
        credential: Zeroizing::new(input.lease_credential.to_vec()),
    })
}

/// Host-held authority for a successor attempt.
pub struct TakeoverGrant {
    pub workflow_name: String,
    pub binding: HandoverRuntimeBinding,
    pub generation: String,
    pub credential: Zeroizing<Vec<u8>>,
}

/// Resolve the source owner and verify all durable takeover evidence atomically.
pub fn prepare_takeover(
    store: &SqliteStore,
    grant: TakeoverGrant,
    now: InstantUtc,
) -> Result<ClaimedWorkAttempt, WorkAdmissionError> {
    if grant.generation.is_empty()
        || grant.workflow_name.is_empty()
        || grant.binding.host_id.is_empty()
    {
        return Err(WorkAdmissionError::Unauthorized);
    }
    let mut attempt = ClaimedWorkAttempt {
        workflow_name: grant.workflow_name,
        binding: grant.binding,
        owner: String::new(),
        generation: grant.generation,
        credential: grant.credential,
    };
    attempt.owner =
        store.immediate_transaction(|tx| takeover::validate_takeover(tx, &attempt, now, true))?;
    Ok(attempt)
}
