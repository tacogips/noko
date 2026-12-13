//! Recovery of a pinned call after an interruption: an output staged before the
//! wave was pinned, and a callee that was running or has an attempt whose effect
//! is unknown.
use crate::error::backend;
use crate::{
    SqliteStore, Tx, attempt_proof, journal, local_fanout, local_fanout_admission, session,
};
use noko_session::{
    ExecutionId, ExecutionStatus, FailureKind, LocalFanoutWave, NestedInvocationPhase, SessionId,
    SessionSnapshot, SessionStatus, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}

impl SqliteStore {
    /// Reclaim a settled, staged source for which no wave was ever pinned. Pinning
    /// is atomic and precedes child admission, so the absence of a wave proves
    /// that nothing was dispatched for this execution. Returns `false` without
    /// changing the claim when a wave exists.
    ///
    /// The caller must hold the exclusive host execution lock.
    pub fn reclaim_unpinned_local_call(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        workflow: &str,
        admission: Option<&serde_json::Value>,
        generation: &str,
        execution: &ExecutionId,
    ) -> Result<bool, StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout_admission::reject_generic_claim(tx, &expected.session_id)?;
            let (name, actual) =
                session::load_owned(tx, &expected.session_id, owner)?.ok_or_else(invalid)?;
            if name != workflow
                || actual != *expected
                || session::admission::read(tx, &expected.session_id)?.as_ref() != admission
            {
                return Err(invalid());
            }
            let pinned: bool = tx
                .connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2)",
                    params![expected.session_id.as_str(), execution.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(backend)?;
            if pinned {
                return Ok(false);
            }
            let source = expected
                .executions
                .iter()
                .find(|entry| &entry.execution_id == execution)
                .ok_or_else(invalid)?;
            if expected.status != SessionStatus::Running
                || source.status != ExecutionStatus::Running
                || source.accepted_output.is_none()
                || source.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&source.step_id)
            {
                return Err(invalid());
            }
            attempt_proof::require_settled(tx, &expected.session_id, owner)?;
            let proven: bool = tx
                .connection()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?3 AND settled=1)",
                    params![expected.session_id.as_str(), owner, execution.as_str()],
                    |row| row.get::<_, i64>(0).map(|v| v != 0),
                )
                .map_err(backend)?;
            if !proven {
                return Err(invalid());
            }
            attempt_proof::fence_claims_in(tx, &expected.session_id)?;
            attempt_proof::insert_claim(tx, &expected.session_id, owner, generation)?;
            Ok(true)
        })
    }

    /// Name a callee that must not be driven again: a direct child that was
    /// already running, as Riela refuses it, or a session below one with an
    /// attempt of unknown effect.
    pub(crate) fn unsettled_local_descendant(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<Option<SessionId>, StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout::guard(tx, expected, wave, owner, generation)?;
            local_fanout::pinned(tx, expected, wave)?;
            uncertain_callee(tx, wave)
        })
    }

    /// Fail the caller of an uncertain callee and settle every session below it,
    /// after re-proving in this transaction that the callee is uncertain and
    /// that only the call's source execution changes.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn fail_unsettled_local(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        wave: &LocalFanoutWave,
        reason: &str,
        receipt: Option<&noko_session::AcceptedReviewReceipt>,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout::guard(tx, expected, wave, owner, generation)?;
            local_fanout::pinned(tx, expected, wave)?;
            if !only_fails_the_call(expected, next, &wave.execution)
                || uncertain_callee(tx, wave)?.is_none()
            {
                return Err(invalid());
            }
            for branch in &wave.branches {
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.phase != NestedInvocationPhase::ChildTerminal {
                    journal::require_recovery_with_reason(tx, &branch.reservation.key, reason)?;
                }
                settle_callee_tree(tx, &branch.reservation.child_session_id, next)?;
            }
            // Riela records a gate result before it dispatches the call, so the
            // receipt survives a call that cannot be settled.
            let publication = receipt.map(|receipt| session::ReviewPublication::Receipt {
                snapshot: next,
                execution: &wave.execution,
                receipt,
            });
            session::save_claimed_authorized(tx, next, false, publication.as_ref())?;
            let changed = tx
                .connection()
                .execute(
                    "UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4",
                    params![
                        expected.session_id.as_str(),
                        owner,
                        generation,
                        wave.execution.as_str()
                    ],
                )
                .map_err(backend)?;
            if changed != 1 {
                return Err(invalid());
            }
            Ok(())
        })
    }
}

const CALLEE_TREE: &str = "WITH RECURSIVE tree(id) AS (SELECT ?1 UNION SELECT s.session_id FROM workflow_runtime_snapshots s JOIN tree ON s.parent_session_id=tree.id) ";

/// A child that has entered its first node stays uncertain while it is running;
/// one that has not entered it can still be run.
fn uncertain_callee(tx: &Tx<'_>, wave: &LocalFanoutWave) -> Result<Option<SessionId>, StoreError> {
    for branch in &wave.branches {
        let child = &branch.reservation.child_session_id;
        match session::load(tx, child) {
            Ok(snapshot)
                if snapshot.status == SessionStatus::Running && !snapshot.executions.is_empty() =>
            {
                return Ok(Some(child.clone()));
            }
            Ok(_) | Err(StoreError::NotFound) => {}
            Err(error) => return Err(error),
        }
        let found: Option<String> = tx
            .connection()
            .query_row(
                &format!("{CALLEE_TREE}SELECT p.session_id FROM workflow_attempt_proofs p JOIN tree ON p.session_id=tree.id WHERE p.settled=0 LIMIT 1"),
                params![child.as_str()],
                |row| row.get(0),
            )
            .optional()
            .map_err(backend)?;
        if let Some(id) = found {
            return SessionId::new(id)
                .map(Some)
                .map_err(|_| StoreError::InvalidId);
        }
    }
    Ok(None)
}

fn only_fails_the_call(
    expected: &SessionSnapshot,
    next: &SessionSnapshot,
    source: &ExecutionId,
) -> bool {
    next.session_id == expected.session_id
        && next.workflow_id == expected.workflow_id
        && next.status == SessionStatus::Failed
        && next.failure_kind == Some(FailureKind::FanoutDispatchFailed)
        && next.current_step_id == expected.current_step_id
        && next.messages == expected.messages
        && next.variables == expected.variables
        && next.executions.len() == expected.executions.len()
        && expected
            .executions
            .iter()
            .zip(&next.executions)
            .all(|(before, after)| {
                if &before.execution_id != source {
                    return before == after;
                }
                before.status == ExecutionStatus::Running
                    && after.status == ExecutionStatus::Completed
                    && after.execution_id == before.execution_id
                    && after.step_id == before.step_id
                    && after.node_id == before.node_id
                    && after.accepted_output == before.accepted_output
            })
        && expected
            .executions
            .iter()
            .any(|e| &e.execution_id == source)
}

/// Fail every non-terminal session of a callee tree and fence its claim, as Riela
/// marks a session failed: running executions end with it. This includes a
/// session admitted but never entered and a suspended one, because the failed
/// caller can no longer drive either. A source whose output was accepted stays
/// completed. Unsettled attempt proofs are left as evidence.
fn settle_callee_tree(
    tx: &Tx<'_>,
    root: &SessionId,
    caller: &SessionSnapshot,
) -> Result<(), StoreError> {
    let mut statement = tx
        .connection()
        .prepare(&format!("{CALLEE_TREE}SELECT id FROM tree"))
        .map_err(backend)?;
    let ids = statement
        .query_map(params![root.as_str()], |row| row.get::<_, String>(0))
        .map_err(backend)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(backend)?;
    for id in ids {
        let id = SessionId::new(id).map_err(|_| StoreError::InvalidId)?;
        let mut snapshot = match session::load(tx, &id) {
            Ok(snapshot) => snapshot,
            Err(StoreError::NotFound) => continue,
            Err(error) => return Err(error),
        };
        if snapshot.status.is_terminal() {
            continue;
        }
        for execution in &mut snapshot.executions {
            if execution.status != ExecutionStatus::Running {
                continue;
            }
            if execution.accepted_output.is_some() {
                execution.status = ExecutionStatus::Completed;
            } else {
                execution.status = ExecutionStatus::Failed;
                execution.failure_kind = Some(FailureKind::FanoutDispatchFailed);
            }
            execution.failure_reason =
                Some("the caller found an unresolved in-flight effect".into());
            execution.completed_at = Some(caller.updated_at);
            if let Some(metadata) = execution.metadata.as_object_mut() {
                metadata.remove("pendingRoutePublication");
            }
        }
        snapshot.status = SessionStatus::Failed;
        snapshot.failure_kind = Some(FailureKind::FanoutDispatchFailed);
        snapshot.updated_at = caller.updated_at;
        session::save_claimed_authorized(tx, &snapshot, false, None)?;
        attempt_proof::fence_claims_in(tx, &id)?;
    }
    Ok(())
}
