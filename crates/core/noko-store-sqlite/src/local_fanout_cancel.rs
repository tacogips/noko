//! Ending a run together with every session its pinned waves admitted, and the
//! operator acknowledgement of a branch step whose effect is unknown.
use crate::error::backend;
use crate::{
    SqliteStore, Tx, attempt_proof, journal, local_fanout_admission, local_fanout_publication,
    session,
};
use chrono::{DateTime, Utc};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, INTERRUPTION_ACKNOWLEDGEMENT_KEY, InterruptedStep,
    LocalFanoutWave, MAX_CROSS_WORKFLOW_DEPTH, NestedInvocationPhase, SessionId, SessionSnapshot,
    SessionStatus, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};
use std::collections::BTreeSet;

const CALLER_CANCELLED: &str = "caller_cancelled";

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}

impl SqliteStore {
    /// Persist the cancelled `next` and end every session its waves admitted in
    /// one transaction. The claim is left reserved for the caller to release.
    pub(crate) fn cancel_claimed_family(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            if next.session_id != expected.session_id || next.status != SessionStatus::Cancelled {
                return Err(invalid());
            }
            session::save_claimed_authorized_with_stored(tx, next, Some(expected), true, None)?;
            cancel_descendants(tx, &next.session_id, next.updated_at)?;
            let changed = tx
                .connection()
                .execute(
                    "UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase IN ('reserved','active')",
                    params![expected.session_id.as_str(), owner, generation],
                )
                .map_err(backend)?;
            if changed != 1 {
                return Err(invalid());
            }
            Ok(())
        })
    }

    /// Cancel a claimed run that no process is driving, such as one left running
    /// by a killed process, together with every session its waves admitted.
    ///
    /// The caller must hold the exclusive host execution lock of `id`.
    pub fn cancel_orphaned_run(
        &self,
        id: &SessionId,
        owner: &str,
        now: DateTime<Utc>,
    ) -> Result<SessionSnapshot, StoreError> {
        self.immediate_transaction(|tx| {
            let (_, mut snapshot) = session::load_owned(tx, id, owner)?.ok_or_else(invalid)?;
            let claimed: bool = tx
                .connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
                    params![id.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(backend)?;
            // A Work attempt ends through its own lease and report lifecycle.
            let work = session::admission::read(tx, id)?
                .is_some_and(|admission| session::admission::is_work_owned(&admission));
            if snapshot.status != SessionStatus::Running || !claimed || work {
                return Err(invalid());
            }
            // A fanout child is ended only together with its root.
            local_fanout_admission::reject_generic_claim(tx, id)?;
            cancel_snapshot(&mut snapshot, now);
            session::save_claimed_authorized(tx, &snapshot, true, None)?;
            attempt_proof::fence_claims_in(tx, id)?;
            cancel_descendants(tx, id, snapshot.updated_at)?;
            Ok(snapshot)
        })
    }

    /// The branch steps below the waves of `source` that were interrupted: still
    /// running, without output and without a proven settlement. A cross-workflow
    /// call settles its own interrupted callee, so it is not listed.
    pub fn interrupted_local_steps(
        &self,
        parent: &SessionId,
        source: &ExecutionId,
    ) -> Result<Vec<InterruptedStep>, StoreError> {
        self.immediate_transaction(|tx| interrupted(tx, parent, source))
    }

    /// Record that an operator accepts the unknown effect of exactly the
    /// interrupted steps of `source`, so that a resume may run them again. The
    /// interrupted attempts stay in the history, marked as acknowledged.
    ///
    /// The caller must hold the exclusive host execution lock of the root.
    pub fn acknowledge_interrupted_steps(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        source: &ExecutionId,
        acknowledged: &BTreeSet<ExecutionId>,
        now: DateTime<Utc>,
    ) -> Result<Vec<InterruptedStep>, StoreError> {
        self.immediate_transaction(|tx| {
            let (_, actual) =
                session::load_owned(tx, &expected.session_id, owner)?.ok_or_else(invalid)?;
            let steps = interrupted(tx, &expected.session_id, source)?;
            let found: BTreeSet<ExecutionId> =
                steps.iter().map(|step| step.execution_id.clone()).collect();
            if actual != *expected || steps.is_empty() || &found != acknowledged {
                return Err(invalid());
            }
            for step in &steps {
                let (_, mut child) =
                    session::load_owned(tx, &step.session_id, owner)?.ok_or_else(invalid)?;
                let execution = child
                    .executions
                    .iter_mut()
                    .find(|entry| entry.execution_id == step.execution_id)
                    .ok_or_else(invalid)?;
                execution.status = ExecutionStatus::Cancelled;
                execution.failure_kind = Some(FailureKind::Cancelled);
                execution.failure_reason = Some(
                    "interrupted with an unknown effect; an operator acknowledged a re-run".into(),
                );
                execution.completed_at = Some(now);
                if !execution.metadata.is_object() {
                    execution.metadata = serde_json::json!({});
                }
                execution.metadata[INTERRUPTION_ACKNOWLEDGEMENT_KEY] = serde_json::json!({
                    "acknowledgedBy": owner,
                    "acknowledgedAt": now,
                });
                child.updated_at = child.updated_at.max(now);
                session::save_claimed_authorized(tx, &child, false, None)?;
                let changed = tx
                    .connection()
                    .execute(
                        "UPDATE workflow_attempt_proofs SET settled=1 WHERE session_id=?1 AND owner=?2 AND attempt_id=?3 AND settled=0",
                        params![step.session_id.as_str(), owner, step.execution_id.as_str()],
                    )
                    .map_err(backend)?;
                if changed != 1 {
                    return Err(invalid());
                }
                attempt_proof::fence_claims_in(tx, &step.session_id)?;
            }
            Ok(steps)
        })
    }
}

/// Every pinned wave of `parent`.
fn waves(tx: &Tx<'_>, parent: &SessionId) -> Result<Vec<LocalFanoutWave>, StoreError> {
    let mut statement = tx
        .connection()
        .prepare("SELECT wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 ORDER BY rowid")
        .map_err(backend)?;
    let rows = statement
        .query_map(params![parent.as_str()], |row| row.get::<_, String>(0))
        .map_err(backend)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(backend)?;
    rows.iter()
        .map(|json| serde_json::from_str(json).map_err(backend))
        .collect()
}

fn admitted(tx: &Tx<'_>, id: &SessionId) -> Result<Option<SessionSnapshot>, StoreError> {
    match session::load(tx, id) {
        Ok(snapshot) => Ok(Some(snapshot)),
        Err(StoreError::NotFound) => Ok(None),
        Err(error) => Err(error),
    }
}

fn interrupted(
    tx: &Tx<'_>,
    parent: &SessionId,
    source: &ExecutionId,
) -> Result<Vec<InterruptedStep>, StoreError> {
    let mut found = Vec::new();
    let mut pending: Vec<(LocalFanoutWave, usize)> = waves(tx, parent)?
        .into_iter()
        .filter(|wave| &wave.execution == source)
        .map(|wave| (wave, 1))
        .collect();
    while let Some((wave, depth)) = pending.pop() {
        if depth > MAX_CROSS_WORKFLOW_DEPTH as usize
            || local_fanout_publication::cross_workflow_call(&wave).is_some()
        {
            continue;
        }
        for branch in &wave.branches {
            let id = &branch.reservation.child_session_id;
            let Some(child) = admitted(tx, id)? else {
                continue;
            };
            if child.status.is_terminal() {
                continue;
            }
            for execution in &child.executions {
                if execution.status != ExecutionStatus::Running {
                    continue;
                }
                if execution.accepted_output.is_some() {
                    pending.extend(
                        waves(tx, id)?
                            .into_iter()
                            .filter(|wave| wave.execution == execution.execution_id)
                            .map(|wave| (wave, depth + 1)),
                    );
                    continue;
                }
                let unsettled: Option<bool> = tx
                    .connection()
                    .query_row(
                        "SELECT settled=0 FROM workflow_attempt_proofs WHERE session_id=?1 AND attempt_id=?2",
                        params![id.as_str(), execution.execution_id.as_str()],
                        |row| row.get::<_, i64>(0).map(|v| v != 0),
                    )
                    .optional()
                    .map_err(backend)?;
                if unsettled == Some(true) {
                    found.push(InterruptedStep {
                        session_id: id.clone(),
                        step_id: execution.step_id.clone(),
                        execution_id: execution.execution_id.clone(),
                    });
                }
            }
        }
    }
    found.sort_by(|left, right| left.session_id.as_str().cmp(right.session_id.as_str()));
    Ok(found)
}

/// End a session and its running executions as Riela ends a cancelled one. No
/// staged output of it can be published any more.
fn cancel_snapshot(snapshot: &mut SessionSnapshot, now: DateTime<Utc>) {
    let now = snapshot.updated_at.max(now);
    for execution in &mut snapshot.executions {
        if execution.status != ExecutionStatus::Running {
            continue;
        }
        execution.status = ExecutionStatus::Cancelled;
        execution.failure_kind = Some(FailureKind::Cancelled);
        execution.completed_at = Some(now);
        execution.accepted_output = None;
        execution.output_digest = None;
        if let Some(metadata) = execution.metadata.as_object_mut() {
            metadata.remove("pendingRoutePublication");
        }
    }
    snapshot.status = SessionStatus::Cancelled;
    snapshot.failure_kind = Some(FailureKind::Cancelled);
    snapshot.updated_at = now;
}

/// End every session the waves below `root` admitted after the owner of `root`
/// was lost and its own session failed (a Work lease that expired). Nothing
/// below a failed root may keep running or hold a live claim. Unsettled attempt
/// proofs stay as evidence. The nested-invocation journal is left as it is (its
/// invocations are not fenced): a failed root never resumes.
pub fn end_descendants_after_owner_loss(
    tx: &Tx<'_>,
    root: &SessionId,
    now: DateTime<Utc>,
) -> Result<(), StoreError> {
    end_descendants(tx, root, now, false)
}

/// Cancel and fence every session admitted by the waves below `root`, and fence
/// the invocations of those waves that never reported. Unsettled attempt proofs
/// are left as evidence.
fn cancel_descendants(tx: &Tx<'_>, root: &SessionId, now: DateTime<Utc>) -> Result<(), StoreError> {
    end_descendants(tx, root, now, true)
}

fn end_descendants(
    tx: &Tx<'_>,
    root: &SessionId,
    now: DateTime<Utc>,
    fence_journal: bool,
) -> Result<(), StoreError> {
    let mut seen = BTreeSet::new();
    let mut pending = vec![root.clone()];
    while let Some(parent) = pending.pop() {
        let entries = if fence_journal {
            journal::list_by_parent(tx, &parent)?
        } else {
            Vec::new()
        };
        for entry in entries {
            if !entry.is_fenced()
                && !matches!(
                    entry.phase,
                    NestedInvocationPhase::ChildTerminal | NestedInvocationPhase::Delivered
                )
            {
                journal::require_recovery_with_reason(
                    tx,
                    &entry.reservation.key,
                    CALLER_CANCELLED,
                )?;
            }
        }
        for wave in waves(tx, &parent)? {
            for branch in wave.branches {
                let id = branch.reservation.child_session_id;
                if !seen.insert(id.as_str().to_owned()) {
                    continue;
                }
                let Some(mut child) = admitted(tx, &id)? else {
                    continue;
                };
                if !child.status.is_terminal() {
                    cancel_snapshot(&mut child, now);
                    session::save_claimed_authorized(tx, &child, true, None)?;
                }
                attempt_proof::fence_claims_in(tx, &id)?;
                pending.push(id);
            }
        }
    }
    Ok(())
}
