//! Claim-fenced local branch journal, separate from legacy Array Batch waves.
use crate::{SqliteStore, Tx, attempt_proof, journal, session};
use noko_session::{
    ExecutionStatus, InvocationKey, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave,
    NestedInvocation, NestedInvocationKind, SessionSnapshot, SessionStatus, StoreError,
};
use rusqlite::{OptionalExtension, params};
use std::collections::HashSet;

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}
fn backend(e: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(e.to_string())
}

pub(crate) fn guard(
    tx: &Tx<'_>,
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    attempt_proof::check_claim(tx, expected, owner, generation)?;
    let active: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4)", params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()], |r| r.get(0)).map_err(backend)?;
    if !active
        || !expected
            .executions
            .iter()
            .any(|e| e.execution_id == wave.execution && e.status == ExecutionStatus::Running)
    {
        return Err(invalid());
    }
    Ok(())
}
pub(crate) fn validate(
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
) -> Result<(), StoreError> {
    if wave.group.is_empty()
        || wave.group.len() > 1024
        || wave.branches.len() > 10_000
        || wave.entry == wave.join
        || !expected.executions.iter().any(|execution| {
            execution.execution_id == wave.execution
                && execution.accepted_output.as_ref() == Some(&wave.input)
        })
    {
        return Err(invalid());
    }
    let mut keys = HashSet::new();
    let mut indices = HashSet::new();
    let mut children = HashSet::new();
    for branch in &wave.branches {
        let r = &branch.reservation;
        let prefix = format!("{}:{}", wave.group.len(), wave.group);
        if r.parent_session_id != expected.session_id
            || r.source_step_execution_id != wave.execution
            || r.kind != NestedInvocationKind::Fanout
            || !r.branch_id.starts_with(&prefix)
            || r.branch_id.len() == prefix.len()
            || r.key
                != InvocationKey::derive(
                    &r.parent_session_id,
                    &r.source_step_execution_id,
                    &r.branch_id,
                )
            || r.child_session_id.as_str() != format!("fanout-{}", r.key.0)
            || r.metadata != serde_json::json!({"groupId":wave.group,"index":branch.index})
            || !keys.insert(&r.key)
            || !indices.insert(branch.index)
            || !children.insert(&r.child_session_id)
        {
            return Err(invalid());
        }
    }
    if serde_json::to_vec(wave).map_err(backend)?.len() > 16_000_000 {
        return Err(invalid());
    }
    Ok(())
}
pub(crate) fn pinned(
    tx: &Tx<'_>,
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
) -> Result<(), StoreError> {
    let old: Option<(String,String)> = tx.connection().query_row("SELECT snapshot_json,wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3", params![expected.session_id.as_str(),wave.execution.as_str(),wave.group], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(backend)?;
    let (snapshot, stored) = old.ok_or(StoreError::NotFound)?;
    let snapshot: SessionSnapshot = serde_json::from_str(&snapshot).map_err(backend)?;
    let stored: LocalFanoutWave = serde_json::from_str(&stored).map_err(backend)?;
    if snapshot != *expected || stored != *wave {
        return Err(invalid());
    }
    Ok(())
}
impl SqliteStore {
    /// Reclaim only a settled, exactly pinned local wave while holding its host lock.
    #[allow(clippy::too_many_arguments)]
    pub fn reclaim_pinned_local_fanout(
        &self,
        expected: &SessionSnapshot,
        owner: &str,
        workflow: &str,
        admission: Option<&serde_json::Value>,
        generation: &str,
        execution: &noko_session::ExecutionId,
        group: &str,
    ) -> Result<LocalFanoutWave, StoreError> {
        self.immediate_transaction(|tx| {
            let (name, actual) = session::load_owned(tx, &expected.session_id, owner)?.ok_or_else(invalid)?;
            if name != workflow || actual != *expected || session::admission::read(tx, &expected.session_id)?.as_ref() != admission {
                return Err(invalid());
            }
            let json: String = tx.connection().query_row(
                "SELECT wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3",
                params![expected.session_id.as_str(), execution.as_str(), group], |row| row.get(0),
            ).optional().map_err(backend)?.ok_or_else(invalid)?;
            let wave: LocalFanoutWave = serde_json::from_str(&json).map_err(backend)?;
            validate(expected, &wave)?;
            pinned(tx, expected, &wave)?;
            let source = expected.executions.iter().find(|entry| &entry.execution_id == execution).ok_or_else(invalid)?;
            if wave.execution != *execution || wave.group != group || wave.branches.is_empty()
                || expected.status != SessionStatus::Running || source.status != ExecutionStatus::Running
                || source.accepted_output.is_none() || source.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&source.step_id)
            { return Err(invalid()); }
            attempt_proof::require_settled(tx, &expected.session_id, owner)?;
            let settled: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs p JOIN workflow_session_claims c ON c.session_id=p.session_id AND c.owner=p.owner AND c.execution_id=p.attempt_id WHERE p.session_id=?1 AND p.owner=?2 AND p.attempt_id=?3 AND p.settled=1 AND c.phase='active')",
                params![expected.session_id.as_str(), owner, execution.as_str()], |row| row.get(0),
            ).map_err(backend)?;
            if !settled { return Err(invalid()); }
            attempt_proof::fence_claims_in(tx, &expected.session_id)?;
            attempt_proof::insert_claim(tx, &expected.session_id, owner, generation)?;
            Ok(wave)
        })
    }

    pub(crate) fn recover_local(
        &self,
        expected: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
        group: &str,
        owner: &str,
        generation: &str,
    ) -> Result<LocalFanoutWave, StoreError> {
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            let json: String = tx.connection().query_row(
                "SELECT wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3",
                params![expected.session_id.as_str(), execution.as_str(), group], |row| row.get(0),
            ).optional().map_err(backend)?.ok_or(StoreError::NotFound)?;
            let wave: LocalFanoutWave = serde_json::from_str(&json).map_err(backend)?;
            if wave.execution != *execution || wave.group != group { return Err(invalid()); }
            validate(expected, &wave)?;
            pinned(tx, expected, &wave)?;
            let source = expected.executions.iter().find(|e| e.execution_id == *execution).ok_or_else(invalid)?;
            if expected.status != SessionStatus::Running || source.status != ExecutionStatus::Running
                || source.accepted_output.is_none() || source.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&source.step_id) { return Err(invalid()); }
            let changed = tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)",
                params![expected.session_id.as_str(), owner, generation, execution.as_str()],
            ).map_err(backend)?;
            if changed != 1 { return Err(invalid()); }
            Ok(wave)
        })
    }
    /// Rebind a proven settled staged source to a newly reserved generation.
    pub(crate) fn resume_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            validate(expected, wave)?;
            pinned(tx, expected, wave)?;
            let source = expected.executions.iter().find(|e| e.execution_id == wave.execution).ok_or_else(invalid)?;
            if expected.status != SessionStatus::Running || source.status != ExecutionStatus::Running
                || source.accepted_output.is_none() || source.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&source.step_id)
            { return Err(invalid()); }
            let changed = tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)",
                params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()],
            ).map_err(backend)?;
            if changed != 1 { return Err(invalid()); }
            Ok(())
        })
    }
    pub(crate) fn pin_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        validate(expected, wave)?;
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)",
                params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()],
            ).map_err(backend)?;
            guard(tx, expected, wave, owner, generation)?;
            let exists: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3)", params![expected.session_id.as_str(),wave.execution.as_str(),wave.group], |r| r.get(0)).map_err(backend)?;
            if exists { return pinned(tx, expected, wave); }
            for branch in &wave.branches {
                if journal::load(tx, &branch.reservation.key)?.is_some() { return Err(invalid()); }
                tx.connection().execute("INSERT INTO workflow_local_fanout_branches VALUES (?1,?2)", params![branch.reservation.key.0, expected.session_id.as_str()]).map_err(backend)?;
            }
            tx.connection().execute("INSERT INTO workflow_local_fanout_waves VALUES (?1,?2,?3,?4,?5)",params![expected.session_id.as_str(), wave.execution.as_str(), wave.group, serde_json::to_string(expected).map_err(backend)?, serde_json::to_string(wave).map_err(backend)?]).map_err(backend)?;
            Ok(())
        })
    }
    pub(crate) fn load_local(
        &self,
        expected: &SessionSnapshot,
        execution: &noko_session::ExecutionId,
        group: &str,
        owner: &str,
        generation: &str,
    ) -> Result<LocalFanoutWave, StoreError> {
        self.immediate_transaction(|tx| {
            let json: String = tx.connection().query_row("SELECT wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3", params![expected.session_id.as_str(), execution.as_str(), group], |row| row.get(0)).optional().map_err(backend)?.ok_or(StoreError::NotFound)?;
            let wave: LocalFanoutWave = serde_json::from_str(&json).map_err(backend)?;
            if wave.execution != *execution || wave.group != group { return Err(invalid()); }
            guard(tx, expected, &wave, owner, generation)?;
            pinned(tx, expected, &wave)?;
            validate(expected, &wave)?;
            Ok(wave)
        })
    }
    pub(crate) fn reserve_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        owner: &str,
        generation: &str,
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            guard(tx, expected, wave, owner, generation)?;
            pinned(tx, expected, wave)?;
            let branch = wave
                .branches
                .iter()
                .find(|b| &b.reservation.key == key)
                .ok_or_else(invalid)?;
            let entry = journal::reserve(tx, &branch.reservation)?;
            if entry.is_fenced() {
                return Err(invalid());
            }
            Ok(entry)
        })
    }
    pub(crate) fn settle_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        receipt: &LocalFanoutReceipt,
        owner: &str,
        generation: &str,
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            guard(tx, expected, wave, owner, generation)?;
            pinned(tx, expected, wave)?;
            let branch = wave
                .branches
                .iter()
                .find(|b| &b.reservation.key == key)
                .ok_or_else(invalid)?;
            let entry = journal::load(tx, key)?.ok_or(StoreError::NotFound)?;
            if entry.reservation != branch.reservation || entry.is_fenced() {
                return Err(invalid());
            }
            let child = session::load(tx, &branch.reservation.child_session_id)?;
            if child.parent_session_id.as_ref() != Some(&expected.session_id)
                || child.root_session_id != expected.root_session_id
                || child.workflow_id != expected.workflow_id
            {
                return Err(invalid());
            }
            match receipt.status {
                LocalFanoutStatus::Completed if child.status == SessionStatus::Completed => {
                    let last = child.executions.last().ok_or_else(invalid)?;
                    let output = if last.completes_root_without_output() == Some(true) {
                        child
                            .messages
                            .iter()
                            .rev()
                            .find(|m| Some(&m.to_step_id) == child.current_step_id.as_ref())
                            .map(|m| &m.payload)
                            .or(last.accepted_output.as_ref())
                    } else {
                        last.accepted_output.as_ref()
                    };
                    if last.status != ExecutionStatus::Completed
                        || output.is_none()
                        || receipt.output.as_ref() != output
                        || journal::list_by_parent(tx, &child.session_id)?
                            .iter()
                            .any(|e| {
                                e.phase != noko_session::NestedInvocationPhase::Delivered
                                    || e.is_fenced()
                            })
                    {
                        return Err(invalid());
                    }
                }
                LocalFanoutStatus::Failed
                    if matches!(
                        child.status,
                        SessionStatus::Failed | SessionStatus::Cancelled
                    ) && receipt.output.is_none()
                        && (child.status == SessionStatus::Cancelled
                            || (child.failure_kind.is_some()
                                && child.failure_kind
                                    != Some(noko_session::FailureKind::MaxStepsExceeded))) =>
                {
                    if journal::list_by_parent(tx, &child.session_id)?
                        .iter()
                        .any(|e| {
                            e.phase != noko_session::NestedInvocationPhase::Delivered
                                || e.is_fenced()
                        })
                    {
                        return Err(invalid());
                    }
                }
                _ => return Err(invalid()),
            }
            let bytes = serde_json::to_vec(receipt).map_err(backend)?;
            journal::record_child_terminal(tx, key, &expected.root_session_id, &bytes)
        })
    }
}

/// Reject use of unfenced generic mutations for keys owned by a local wave.
pub(crate) fn reject_generic(tx: &Tx<'_>, key: &InvocationKey) -> Result<(), StoreError> {
    let exists: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_branches WHERE invocation_key=?1)",
            [&key.0],
            |r| r.get(0),
        )
        .map_err(backend)?;
    if exists { Err(invalid()) } else { Ok(()) }
}
