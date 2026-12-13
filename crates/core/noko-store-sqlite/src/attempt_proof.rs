//! Durable attempt fences, independent of mutable snapshots and launch options.
use crate::error::backend;
use crate::{SqliteStore, Tx};
use noko_session::{ExecutionId, SessionId, store::StoreError};
use noko_sqlitex::turso::params;

/// Reserve an attempt in the caller's immediate transaction before dispatch.
/// A session can have only one unsettled attempt and attempt identifiers cannot be reused.
pub fn reserve(
    tx: &Tx<'_>,
    session: &SessionId,
    owner: &str,
    attempt: &ExecutionId,
) -> Result<(), StoreError> {
    reserve_inner(tx, session, owner, attempt, None)
}

fn reserve_inner(
    tx: &Tx<'_>,
    session: &SessionId,
    owner: &str,
    attempt: &ExecutionId,
    generation: Option<&str>,
) -> Result<(), StoreError> {
    if owner.is_empty() {
        return Err(StoreError::InvalidId);
    }
    let changed = tx.connection().execute(
        "INSERT INTO workflow_attempt_proofs(session_id, attempt_id, owner) SELECT session_id, ?3, owner FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2 AND NOT EXISTS (SELECT 1 FROM workflow_monitor_restarts WHERE session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND (settled=0 OR attempt_id=?3)) AND ((?4 IS NULL AND NOT EXISTS (SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase IN ('reserved','active'))) OR (?4 IS NOT NULL AND EXISTS (SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?4 AND phase='active' AND execution_id=?3)))",
        params![session.as_str(), owner, attempt.as_str(), generation],
    ).map_err(backend)?;
    if changed != 1 {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

/// Record a proven settlement exactly once for the authenticated owner and attempt.
/// Callers must establish proof before calling; cancellation alone is not proof.
pub fn settle(
    tx: &Tx<'_>,
    session: &SessionId,
    owner: &str,
    attempt: &ExecutionId,
) -> Result<(), StoreError> {
    let changed = tx.connection().execute(
        "UPDATE workflow_attempt_proofs SET settled=1 WHERE session_id=?1 AND owner=?2 AND attempt_id=?3 AND settled=0 AND EXISTS (SELECT 1 FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2) AND NOT EXISTS (SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1) AND NOT EXISTS (SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase IN ('reserved','active'))",
        params![session.as_str(), owner, attempt.as_str()],
    ).map_err(backend)?;
    if changed != 1 {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

/// Reject recovery when any attempt lacks a proven settlement.
/// This must run inside the same immediate transaction as the recovery mutation.
pub fn require_settled(tx: &Tx<'_>, session: &SessionId, owner: &str) -> Result<(), StoreError> {
    let allowed: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0) AND NOT EXISTS(SELECT 1 FROM workflow_monitor_restarts WHERE session_id=?1)",
        params![session.as_str(), owner], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !allowed {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

impl SqliteStore {
    /// Persist an owner-bound fence before a proof-aware attempt starts.
    pub fn reserve_attempt_proof(
        &self,
        session: &SessionId,
        owner: &str,
        attempt: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| reserve(tx, session, owner, attempt))
    }
    /// Persist a caller-established settlement proof for the exact attempt.
    pub fn settle_attempt_proof(
        &self,
        session: &SessionId,
        owner: &str,
        attempt: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| settle(tx, session, owner, attempt))
    }
}

/// Atomically create a new, protocol-covered session with its first reservation.
/// The caller must hold the host execution lock before using this capability.
pub fn create_claimed(
    store: &SqliteStore,
    snapshot: &noko_session::model::SessionSnapshot,
    owner: &str,
    workflow: &str,
    admission: &serde_json::Value,
    generation: &str,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        create_claimed_in(tx, snapshot, owner, workflow, admission, generation)
    })
}

/// Create a protocol-covered session within the caller's immediate transaction.
/// A savepoint rolls back all admission writes on error, even if the caller commits.
pub fn create_claimed_in(
    tx: &Tx<'_>,
    snapshot: &noko_session::model::SessionSnapshot,
    owner: &str,
    workflow: &str,
    admission: &serde_json::Value,
    generation: &str,
) -> Result<(), StoreError> {
    if generation.is_empty()
        || !snapshot.executions.is_empty()
        || !snapshot.messages.is_empty()
        || snapshot.status != noko_session::model::SessionStatus::Created
    {
        return Err(StoreError::InvocationConflict);
    }
    let bytes = crate::session::admission::encode(admission)?;
    let conn = tx.connection();
    conn.execute_batch("SAVEPOINT noko_create_claimed")
        .map_err(backend)?;
    let result = (|| {
        crate::session::create_owned(tx, snapshot, owner, workflow)?;
        crate::session::admission::insert(tx, &snapshot.session_id, &bytes)?;
        conn.execute(
            "INSERT INTO workflow_claim_protocol VALUES (?1,1)",
            params![snapshot.session_id.as_str()],
        )
        .map_err(backend)?;
        insert_claim(tx, &snapshot.session_id, owner, generation)
    })();
    match result {
        Ok(()) => conn
            .execute_batch("RELEASE noko_create_claimed")
            .map_err(backend),
        Err(error) => {
            conn.execute_batch("ROLLBACK TO noko_create_claimed; RELEASE noko_create_claimed")
                .map_err(backend)?;
            Err(error)
        }
    }
}

pub(crate) fn insert_claim(
    tx: &Tx<'_>,
    session: &SessionId,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    if generation.is_empty() {
        return Err(StoreError::InvalidId);
    }
    let changed = tx.connection().execute(
        "INSERT OR IGNORE INTO workflow_session_claims(session_id,generation,owner,phase) SELECT ?1,?3,?2,'reserved' WHERE EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1 AND version=1) AND EXISTS(SELECT 1 FROM workflow_execution_owners WHERE session_id=?1 AND owner=?2) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0) AND NOT EXISTS(SELECT 1 FROM workflow_monitor_restarts WHERE session_id=?1)",
        params![session.as_str(), owner, generation],
    ).map_err(backend)?;
    if changed != 1 {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

/// Fence all live generations for an owner-lost session within the caller's transaction.
/// Unsettled execution proofs remain unsettled and continue to block recovery.
pub fn fence_claims_in(tx: &Tx<'_>, session: &SessionId) -> Result<(), StoreError> {
    tx.connection().execute(
        "UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND phase IN ('reserved','active')",
        params![session.as_str()],
    ).map_err(backend)?;
    Ok(())
}

/// Reserve an idle covered session after comparing the complete trusted read set.
pub fn claim(
    store: &SqliteStore,
    expected: &noko_session::model::SessionSnapshot,
    owner: &str,
    workflow: &str,
    admission: Option<&serde_json::Value>,
    generation: &str,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        crate::local_fanout_admission::reject_generic_claim(tx, &expected.session_id)?;
        let (actual_workflow, actual) =
            crate::session::load_owned(tx, &expected.session_id, owner)?
                .ok_or(StoreError::InvocationConflict)?;
        if actual_workflow != workflow
            || actual != *expected
            || actual.status.is_terminal()
            || crate::session::admission::read(tx, &expected.session_id)?.as_ref() != admission
        {
            return Err(StoreError::InvocationConflict);
        }
        insert_claim(tx, &expected.session_id, owner, generation)
    })
}

/// Transfer a reserved generation to exactly one attempt and its running snapshot.
pub fn transfer(
    store: &SqliteStore,
    expected: &noko_session::model::SessionSnapshot,
    running: &noko_session::model::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
) -> Result<(), StoreError> {
    use noko_session::model::ExecutionStatus;
    let mut prior = running.clone();
    let added = prior.executions.pop();
    prior.status = expected.status;
    prior.updated_at = expected.updated_at;
    prior.current_step_id = expected.current_step_id.clone();
    if running.status != noko_session::model::SessionStatus::Running
        || prior != *expected
        || expected
            .executions
            .iter()
            .any(|entry| entry.execution_id == *execution)
        || !added.is_some_and(|entry| {
            entry.execution_id == *execution
                && entry.status == ExecutionStatus::Running
                && entry.completed_at.is_none()
                && running.current_step_id.as_ref() == Some(&entry.step_id)
        })
    {
        return Err(StoreError::InvocationConflict);
    }
    store.immediate_transaction(|tx| {
        check_claim(tx, expected, owner, generation)?;
        let changed = tx.connection().execute("UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved'", params![expected.session_id.as_str(), owner, generation, execution.as_str()]).map_err(backend)?;
        if changed != 1 { return Err(StoreError::InvocationConflict); }
        reserve_inner(tx, &expected.session_id, owner, execution, Some(generation))?;
        crate::session::save_claimed_authorized_with_stored(tx, running, Some(expected), false, None)
    })
}

/// Release a reservation only while it has never been transferred to an attempt.
///
/// The caller must hold the exclusive host execution lock and possess the exact
/// generation capability, and must prove it has not dispatched outside transfer.
/// This operation cannot prove those host-side conditions itself.
pub fn release_reserved(
    store: &SqliteStore,
    session: &SessionId,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        crate::local_fanout_admission::check_parent(tx, session, generation)?;
        let changed = tx.connection().execute("UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved'", params![session.as_str(), owner, generation]).map_err(backend)?;
        if changed != 1 { return Err(StoreError::InvocationConflict); }
        Ok(())
    })
}

/// Save a snapshot only while the exact owner and generation still hold the claim.
/// The expected snapshot provides optimistic concurrency control for receipts and writes.
pub fn save_claimed(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        check_claim(tx, expected, owner, generation)?;
        if next.session_id != expected.session_id {
            return Err(StoreError::InvocationConflict);
        }
        crate::session::save_claimed_authorized_with_stored(tx, next, Some(expected), false, None)
    })
}

pub(crate) fn check_claim(
    tx: &Tx<'_>,
    expected: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    let (_, actual) = crate::session::load_owned(tx, &expected.session_id, owner)?
        .ok_or(StoreError::InvocationConflict)?;
    let current: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase IN ('reserved','active'))",
        params![expected.session_id.as_str(), owner, generation], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    crate::local_fanout_admission::check_parent(tx, &expected.session_id, generation)?;
    if actual != *expected || !current {
        return Err(StoreError::InvocationConflict);
    }
    Ok(())
}

/// Atomically persist a proven worker settlement and its resulting snapshot.
/// Caller must establish the worker's disposition; uncertainty must retain the claim.
pub fn settle_claimed(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
) -> Result<(), StoreError> {
    settle_claimed_inner(store, expected, next, owner, generation, execution, false)
}

/// Settle a worker and atomically persist its authenticated review stage.
pub fn settle_claimed_review(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
) -> Result<(), StoreError> {
    settle_claimed_inner(store, expected, next, owner, generation, execution, true)
}

fn settle_claimed_inner(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
    review: bool,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        check_claim(tx, expected, owner, generation)?;
        if next.session_id != expected.session_id {
            return Err(StoreError::InvocationConflict);
        }
        let previous = expected.executions.iter().filter(|entry| &entry.execution_id == execution).collect::<Vec<_>>();
        let result = next.executions.iter().filter(|entry| &entry.execution_id == execution).collect::<Vec<_>>();
        if previous.len() != 1 || result.len() != 1
            || previous[0].status != noko_session::ExecutionStatus::Running
            || (result[0].status == noko_session::ExecutionStatus::Running
                && (result[0].accepted_output.is_none() || result[0].pending_route_publication().is_none()))
        {
            return Err(StoreError::InvocationConflict);
        }
        let changed = tx.connection().execute(
            "UPDATE workflow_attempt_proofs SET settled=1 WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=0 AND EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4)",
            params![expected.session_id.as_str(), owner, generation, execution.as_str()],
        ).map_err(backend)?;
        if changed != 1 {
            return Err(StoreError::InvocationConflict);
        }
        if review {
            let publication = crate::session::ReviewPublication::Stage { snapshot: next, execution };
            crate::session::save_claimed_authorized_with_stored(tx, next, Some(expected), false, Some(&publication))
        } else {
            crate::session::save_claimed_authorized_with_stored(tx, next, Some(expected), next.status == noko_session::SessionStatus::Cancelled, None)
        }
    })
}

/// Commit publication and either retain the claim for another step or release it.
/// The active execution must already have been settled by `settle_claimed`.
pub fn finish_claimed_attempt(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
    release: bool,
) -> Result<(), StoreError> {
    finish_claimed_inner(
        store, expected, next, owner, generation, execution, release, None,
    )
}

/// Publish an authenticated review receipt and advance the exact settled claim atomically.
#[allow(clippy::too_many_arguments)]
pub fn finish_claimed_review(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
    release: bool,
    receipt: &noko_session::AcceptedReviewReceipt,
) -> Result<(), StoreError> {
    finish_claimed_inner(
        store,
        expected,
        next,
        owner,
        generation,
        execution,
        release,
        Some(receipt),
    )
}

#[allow(clippy::too_many_arguments)]
fn finish_claimed_inner(
    store: &SqliteStore,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
    execution: &ExecutionId,
    release: bool,
    receipt: Option<&noko_session::AcceptedReviewReceipt>,
) -> Result<(), StoreError> {
    store.immediate_transaction(|tx| {
        check_claim(tx, expected, owner, generation)?;
        if next.session_id != expected.session_id {
            return Err(StoreError::InvocationConflict);
        }
        if release && !(next.status.is_terminal() || next.status == noko_session::SessionStatus::Suspended) {
            return Err(StoreError::InvocationConflict);
        }
        let phase = if release { "released" } else { "reserved" };
        let changed = tx.connection().execute(
            "UPDATE workflow_session_claims SET phase=?5, execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4 AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1)",
            params![expected.session_id.as_str(), owner, generation, execution.as_str(), phase],
        ).map_err(backend)?;
        if changed != 1 {
            return Err(StoreError::InvocationConflict);
        }
        if let Some(receipt) = receipt {
            let publication = crate::session::ReviewPublication::Receipt { snapshot: next, execution, receipt };
            crate::session::save_claimed_authorized_with_stored(tx, next, Some(expected), false, Some(&publication))
        } else {
            crate::session::save_claimed_authorized_with_stored(tx, next, Some(expected), next.status == noko_session::SessionStatus::Cancelled, None)
        }
    })
}

/// Release a reserved generation and persist its terminal or suspended snapshot.
///
/// This transaction-scoped variant permits the host to atomically combine the
/// release with authenticated handover staging. The expected snapshot must be
/// the current snapshot in the transaction, including any preceding staging.
pub fn release_claimed_in_transaction(
    tx: &Tx<'_>,
    expected: &noko_session::SessionSnapshot,
    next: &noko_session::SessionSnapshot,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    if next.session_id != expected.session_id
        || !(next.status.is_terminal() || next.status == noko_session::SessionStatus::Suspended)
    {
        return Err(StoreError::InvocationConflict);
    }
    check_claim(tx, expected, owner, generation)?;
    let changed = tx.connection().execute(
        "UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved'",
        params![expected.session_id.as_str(), owner, generation],
    ).map_err(backend)?;
    if changed != 1 {
        return Err(StoreError::InvocationConflict);
    }
    crate::session::save_claimed_authorized_with_stored(
        tx,
        next,
        Some(expected),
        next.status == noko_session::SessionStatus::Cancelled,
        None,
    )
}

/// A capability bound to an owner, session and exact durable generation.
pub struct ClaimedStore<'a> {
    store: &'a SqliteStore,
    session: SessionId,
    owner: String,
    generation: String,
}

impl<'a> ClaimedStore<'a> {
    /// Bind only after admission has committed and while the host holds its execution lock.
    pub fn bind(
        store: &'a SqliteStore,
        expected: &noko_session::SessionSnapshot,
        owner: &str,
        generation: &str,
    ) -> Result<Self, StoreError> {
        store.immediate_transaction(|tx| check_claim(tx, expected, owner, generation))?;
        Ok(Self {
            store,
            session: expected.session_id.clone(),
            owner: owner.to_owned(),
            generation: generation.to_owned(),
        })
    }

    fn check_session(&self, expected: &noko_session::SessionSnapshot) -> Result<(), StoreError> {
        if expected.session_id == self.session {
            Ok(())
        } else {
            Err(StoreError::InvalidId)
        }
    }
}

#[path = "attempt_proof/claimed_git.rs"]
mod claimed_git;

impl noko_session::ClaimedSessionStore for ClaimedStore<'_> {
    fn git_finalization(&self) -> Option<&dyn noko_session::GitFinalizationStore> {
        Some(self)
    }
    fn is_local_fanout_child(
        &self,
        expected: &noko_session::SessionSnapshot,
    ) -> Result<bool, StoreError> {
        self.check_session(expected)?;
        self.store.immediate_transaction(|tx| {
            check_claim(tx, expected, &self.owner, &self.generation)?;
            tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_child_claims WHERE child_session_id=?1 AND child_generation=?2)",
                params![self.session.as_str(), self.generation],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)
        })
    }
    fn record_route(
        &self,
        expected: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        identity: &str,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.record_claimed_direct_route(
            expected,
            &self.owner,
            &self.generation,
            execution,
            identity,
        )
    }
    fn save_claimed(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        save_claimed(self.store, expected, next, &self.owner, &self.generation)
    }
    fn release_claimed(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        if next.session_id != expected.session_id
            || !(next.status.is_terminal() || next.status == noko_session::SessionStatus::Suspended)
        {
            return Err(StoreError::InvocationConflict);
        }
        self.store.immediate_transaction(|tx| {
            release_claimed_in_transaction(tx, expected, next, &self.owner, &self.generation)
        })
    }
    fn cancel_claimed_family(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .cancel_claimed_family(expected, next, &self.owner, &self.generation)
    }
    fn transfer_claimed(
        &self,
        expected: &noko_session::SessionSnapshot,
        running: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        transfer(
            self.store,
            expected,
            running,
            &self.owner,
            &self.generation,
            execution,
        )
    }
    fn settle_claimed(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        review: bool,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        settle_claimed_inner(
            self.store,
            expected,
            next,
            &self.owner,
            &self.generation,
            execution,
            review,
        )
    }
    fn prepare_empty_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        group: &str,
        join: &noko_workflow::model::StepId,
        context: &serde_json::Value,
        shared_workspace: bool,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        let wave = crate::fanout::FanoutJoinWave {
            key: crate::fanout::FanoutJoinKey {
                workflow_id: expected.workflow_id.clone(),
                parent_session_id: expected.session_id.clone(),
                source_execution_id: execution.clone(),
                group_id: group.to_owned(),
            },
            branches: Vec::new(),
            context: serde_json::json!({"version": 1, "identityKey": "id", "context": context, "batchDigests": []}),
            join_step_id: Some(join.clone()),
            shared_workspace,
        };
        self.store
            .prepare_claimed_fanout_join(&wave, expected, &self.owner, &self.generation)
    }
    fn pin_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .pin_local(expected, wave, &self.owner, &self.generation)
    }
    fn load_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        group: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.check_session(expected)?;
        self.store
            .load_local(expected, execution, group, &self.owner, &self.generation)
    }
    fn resume_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .resume_local(expected, wave, &self.owner, &self.generation)
    }
    fn recover_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        group: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.check_session(expected)?;
        self.store
            .recover_local(expected, execution, group, &self.owner, &self.generation)
    }
    fn verify_local_fanout_wave(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .verify_local_wave(expected, wave, &self.owner, &self.generation)
    }
    fn read_local_fanout_receipts(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<
        Vec<(
            noko_session::InvocationKey,
            noko_session::LocalFanoutReceipt,
        )>,
        StoreError,
    > {
        self.check_session(expected)?;
        self.store
            .read_local_receipts(expected, wave, &self.owner, &self.generation)
    }
    fn skip_local_fanout_branch(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        key: &noko_session::InvocationKey,
        receipt: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.check_session(expected)?;
        self.store
            .skip_local(expected, wave, key, receipt, &self.owner, &self.generation)
    }
    fn unsettled_local_fanout_descendant(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<Option<SessionId>, StoreError> {
        self.check_session(expected)?;
        self.store
            .unsettled_local_descendant(expected, wave, &self.owner, &self.generation)
    }
    fn fail_unsettled_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        reason: &str,
        receipt: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.fail_unsettled_local(
            expected,
            next,
            wave,
            reason,
            receipt,
            &self.owner,
            &self.generation,
        )
    }
    fn fence_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        reason: &str,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .fence_local(expected, wave, reason, &self.owner, &self.generation)
    }
    fn hold_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store
            .hold_local(expected, wave, &self.owner, &self.generation)
    }
    fn reserve_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        key: &noko_session::InvocationKey,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.check_session(expected)?;
        self.store
            .reserve_local(expected, wave, key, &self.owner, &self.generation)
    }
    fn admit_local_fanout_child(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        key: &noko_session::InvocationKey,
        initial: &noko_session::SessionSnapshot,
        child_generation: &str,
    ) -> Result<noko_session::SessionSnapshot, StoreError> {
        self.check_session(expected)?;
        self.store.admit_local_child(
            expected,
            wave,
            key,
            initial,
            &self.owner,
            &self.generation,
            child_generation,
        )
    }
    fn bind_local_fanout_child<'s>(
        &'s self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        key: &noko_session::InvocationKey,
        child: &noko_session::SessionSnapshot,
        child_generation: &str,
    ) -> Result<Box<dyn noko_session::ClaimedSessionStore + 's>, StoreError> {
        self.check_session(expected)?;
        let branch = wave
            .branches
            .iter()
            .find(|branch| &branch.reservation.key == key)
            .ok_or(StoreError::InvocationConflict)?;
        if branch.reservation.child_session_id != child.session_id {
            return Err(StoreError::InvocationConflict);
        }
        self.store.immediate_transaction(|tx| {
            crate::local_fanout::guard(tx, expected, wave, &self.owner, &self.generation)?;
            crate::local_fanout::pinned(tx, expected, wave)
        })?;
        Ok(Box::new(ClaimedStore::bind(
            self.store,
            child,
            &self.owner,
            child_generation,
        )?))
    }
    fn settle_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        key: &noko_session::InvocationKey,
        receipt: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.check_session(expected)?;
        self.store
            .settle_local(expected, wave, key, receipt, &self.owner, &self.generation)
    }
    fn publish_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.publish_local(
            expected,
            next,
            wave,
            None,
            None,
            &self.owner,
            &self.generation,
        )
    }
    fn publish_reviewed_local_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        receipt: &noko_session::AcceptedReviewReceipt,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.publish_local(
            expected,
            next,
            wave,
            None,
            Some(receipt),
            &self.owner,
            &self.generation,
        )
    }
    fn resume_staged_publication(
        &self,
        expected: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.immediate_transaction(|tx| {
            check_claim(tx, expected, &self.owner, &self.generation)?;
            let changed = tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND (phase='reserved' OR (phase='active' AND execution_id=?4)) AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)",
                params![self.session.as_str(), self.owner, self.generation, execution.as_str()],
            ).map_err(backend)?;
            if changed == 1 {
                Ok(())
            } else {
                Err(StoreError::InvocationConflict)
            }
        })
    }
    fn check_review_stage(
        &self,
        snapshot: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
    ) -> Result<bool, StoreError> {
        self.check_session(snapshot)?;
        noko_session::ReviewPublisher::check_review_stage(self.store, snapshot, execution)
    }
    fn publish_local_fanout_with_evidence(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
        evidence: &serde_json::Value,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        self.store.publish_local(
            expected,
            next,
            wave,
            Some(evidence),
            None,
            &self.owner,
            &self.generation,
        )
    }
    fn settle_fanout(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        group: &str,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        let key = crate::fanout::FanoutJoinKey {
            workflow_id: expected.workflow_id.clone(),
            parent_session_id: expected.session_id.clone(),
            source_execution_id: execution.clone(),
            group_id: group.to_owned(),
        };
        self.store
            .settle_claimed_fanout_join(&key, expected, next, &self.owner, &self.generation)
            .map(|_| ())
    }
    fn publish_claimed(
        &self,
        expected: &noko_session::SessionSnapshot,
        next: &noko_session::SessionSnapshot,
        execution: &ExecutionId,
        release: bool,
        receipt: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.check_session(expected)?;
        finish_claimed_inner(
            self.store,
            expected,
            next,
            &self.owner,
            &self.generation,
            execution,
            release,
            receipt,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owner_attempt_and_reopen_fence() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("test.sqlite");
        let session = SessionId::new("session").unwrap();
        let attempt = ExecutionId::new("attempt").unwrap();
        let other = ExecutionId::new("other").unwrap();
        let mut db = crate::test_db::TestDb::open(&path).unwrap();
        db.execute_batch(crate::session::SCHEMA).unwrap();
        db.execute(
            "INSERT INTO workflow_execution_owners VALUES (?1, 'owner', 'workflow')",
            params![session.as_str()],
        )
        .unwrap();
        {
            let transaction = db.transaction().unwrap();
            let tx = Tx::new(&transaction);
            assert!(reserve(&tx, &session, "foreign", &attempt).is_err());
            reserve(&tx, &session, "owner", &attempt).unwrap();
            assert!(reserve(&tx, &session, "owner", &other).is_err());
            assert!(settle(&tx, &session, "foreign", &attempt).is_err());
            assert!(settle(&tx, &session, "owner", &other).is_err());
            assert!(require_settled(&tx, &session, "owner").is_err());
            transaction.commit().unwrap();
        }
        drop(db);
        let mut db = crate::test_db::TestDb::open(&path).unwrap();
        let transaction = db.transaction().unwrap();
        let tx = Tx::new(&transaction);
        assert!(require_settled(&tx, &session, "owner").is_err());
        assert!(require_settled(&tx, &session, "foreign").is_err());
        settle(&tx, &session, "owner", &attempt).unwrap();
        assert!(settle(&tx, &session, "owner", &attempt).is_err());
        assert!(reserve(&tx, &session, "owner", &attempt).is_err());
        require_settled(&tx, &session, "owner").unwrap();
        reserve(&tx, &session, "owner", &other).unwrap();
        assert!(require_settled(&tx, &session, "owner").is_err());
        transaction.commit().unwrap();
    }
}
