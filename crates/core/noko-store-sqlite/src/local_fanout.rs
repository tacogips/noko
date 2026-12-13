//! Claim-fenced local branch journal, separate from legacy Array Batch waves.
use crate::error::backend;
use crate::{SqliteStore, Tx, attempt_proof, journal, session};
use noko_session::{
    ExecutionStatus, InvocationKey, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave,
    NestedInvocation, NestedInvocationKind, NestedReservation, PinnedCallee, SessionSnapshot,
    SessionStatus, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};
use std::collections::HashSet;

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}

fn reservation_bytes(reservation: &NestedReservation) -> Result<Vec<u8>, StoreError> {
    let mut reservation = reservation.clone();
    reservation.metadata.sort_all_objects();
    serde_json::to_vec(&reservation).map_err(backend)
}

fn receipt_bytes(receipt: &LocalFanoutReceipt) -> Result<Vec<u8>, StoreError> {
    let mut receipt = receipt.clone();
    if let Some(output) = &mut receipt.output {
        output.sort_all_objects();
    }
    serde_json::to_vec(&receipt).map_err(backend)
}

pub(crate) fn guard(
    tx: &Tx<'_>,
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    attempt_proof::check_claim(tx, expected, owner, generation)?;
    let active: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4)", params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()], |r| r.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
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
pub(crate) fn wave_callee(wave: &LocalFanoutWave) -> Result<Option<PinnedCallee>, StoreError> {
    let mut callee = None;
    for (index, branch) in wave.branches.iter().enumerate() {
        let current = if branch.reservation.metadata.get("dispatchVersion").is_some() {
            noko_session::LocalFanoutDispatch::from_metadata(&branch.reservation.metadata)?.callee
        } else {
            None
        };
        if current
            .as_ref()
            .is_some_and(|pin| pin.entry_step_id != wave.entry)
            || (index > 0 && current != callee)
        {
            return Err(invalid());
        }
        callee = current;
    }
    Ok(callee)
}

pub(crate) fn validate(
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
    callee: Option<&PinnedCallee>,
) -> Result<(), StoreError> {
    if wave.group.is_empty()
        || wave.group.len() > 1024
        || wave.branches.len() > 10_000
        || (callee.is_none() && wave.entry == wave.join)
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
            || r.metadata
                .get("groupId")
                .and_then(serde_json::Value::as_str)
                != Some(wave.group.as_str())
            || r.metadata.get("index").and_then(serde_json::Value::as_u64)
                != u64::try_from(branch.index).ok()
            || (r.metadata.get("dispatchVersion").is_none()
                && r.metadata != serde_json::json!({"groupId": wave.group, "index": branch.index}))
            || !keys.insert(&r.key)
            || !indices.insert(branch.index)
            || !children.insert(&r.child_session_id)
        {
            return Err(invalid());
        }
    }
    let versioned = wave
        .branches
        .iter()
        .any(|b| b.reservation.metadata.get("dispatchVersion").is_some());
    if versioned {
        let mut graph = Vec::with_capacity(wave.branches.len());
        let mut shared_workspace = None;
        for branch in &wave.branches {
            let dispatch =
                noko_session::LocalFanoutDispatch::from_metadata(&branch.reservation.metadata)?;
            if dispatch.group_id != wave.group
                || dispatch.index != branch.index
                || dispatch.branch_id.is_empty()
                || dispatch.branch_id.len() > 128
                || dispatch.depends_on.len() > 255
                || shared_workspace.is_some_and(|value| value != dispatch.shared_workspace)
            {
                return Err(invalid());
            }
            shared_workspace = Some(dispatch.shared_workspace);
            graph.push(noko_workflow::fanout::Branch {
                id: dispatch.branch_id,
                depends_on: dispatch.depends_on,
            });
        }
        noko_workflow::fanout::select_wave(&graph, &std::collections::BTreeSet::new())
            .map_err(|_| invalid())?;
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
// Verify every member under the same store transaction before any child is admitted.
pub(crate) fn verify_prepared_wave(
    tx: &Tx<'_>,
    wave: &LocalFanoutWave,
    callee: Option<&PinnedCallee>,
) -> Result<(), StoreError> {
    let callee = noko_session::callee_journal_bytes(callee, &wave.entry, &wave.join)?;
    for branch in &wave.branches {
        let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
        if entry.reservation != branch.reservation || entry.is_fenced() {
            return Err(invalid());
        }
        let reservation = reservation_bytes(&branch.reservation)?;
        if journal::hydrate(tx, &branch.reservation.key, "reservation")? != reservation
            || journal::hydrate(tx, &branch.reservation.key, "callee")? != callee
        {
            return Err(invalid());
        }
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
            let callee = wave_callee(&wave)?;
            validate(expected, &wave, callee.as_ref())?;
            pinned(tx, expected, &wave)?;
            verify_prepared_wave(tx, &wave, callee.as_ref())?;
            let source = expected.executions.iter().find(|entry| &entry.execution_id == execution).ok_or_else(invalid)?;
            if wave.execution != *execution || wave.group != group
                || expected.status != SessionStatus::Running || source.status != ExecutionStatus::Running
                || source.accepted_output.is_none() || source.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&source.step_id)
            { return Err(invalid()); }
            attempt_proof::require_settled(tx, &expected.session_id, owner)?;
            let settled: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs p JOIN workflow_session_claims c ON c.session_id=p.session_id AND c.owner=p.owner AND c.execution_id=p.attempt_id WHERE p.session_id=?1 AND p.owner=?2 AND p.attempt_id=?3 AND p.settled=1 AND c.phase='active')",
                params![expected.session_id.as_str(), owner, execution.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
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
            let callee = wave_callee(&wave)?;
            validate(expected, &wave, callee.as_ref())?;
            pinned(tx, expected, &wave)?;
            verify_prepared_wave(tx, &wave, callee.as_ref())?;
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
            let callee = wave_callee(wave)?;
            validate(expected, wave, callee.as_ref())?;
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
        let callee = wave_callee(wave)?;
        validate(expected, wave, callee.as_ref())?;
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='active', execution_id=?4 WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='reserved' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)",
                params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()],
            ).map_err(backend)?;
            guard(tx, expected, wave, owner, generation)?;
            let exists: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3)", params![expected.session_id.as_str(),wave.execution.as_str(),wave.group], |r| r.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
            if exists {
                pinned(tx, expected, wave)?;
                return verify_prepared_wave(tx, wave, callee.as_ref());
            }
            // P1: reserve and check all entries before attaching any payload.
            for branch in &wave.branches {
                let entry = journal::reserve(tx, &branch.reservation)?;
                if entry.is_fenced() { return Err(invalid()); }
            }
            let callee_bytes = noko_session::callee_journal_bytes(callee.as_ref(), &wave.entry, &wave.join)?;
            // P2: pin both payload roles for every branch under this transaction.
            for branch in &wave.branches {
                let reservation = reservation_bytes(&branch.reservation)?;
                journal::attach(tx, &branch.reservation.key, &expected.root_session_id, "reservation", &reservation)?;
                journal::attach(tx, &branch.reservation.key, &expected.root_session_id, "callee", &callee_bytes)?;
                tx.connection().execute("INSERT INTO workflow_local_fanout_branches VALUES (?1,?2)", params![branch.reservation.key.0, expected.session_id.as_str()]).map_err(backend)?;
            }
            verify_prepared_wave(tx, wave, callee.as_ref())?;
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
            let callee = wave_callee(&wave)?;
            validate(expected, &wave, callee.as_ref())?;
            verify_prepared_wave(tx, &wave, callee.as_ref())?;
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
            let callee = wave_callee(wave)?;
            if child.parent_session_id.as_ref() != Some(&expected.session_id)
                || child.root_session_id != expected.root_session_id
                || child.workflow_id
                    != *callee
                        .as_ref()
                        .map_or(&expected.workflow_id, |pin| &pin.workflow_id)
            {
                return Err(invalid());
            }
            match receipt.status {
                LocalFanoutStatus::Completed
                    if child.status == SessionStatus::Completed
                        && receipt.failure_kind.is_none() =>
                {
                    let last = child.executions.last().ok_or_else(invalid)?;
                    let output =
                        if callee.is_none() && last.completes_root_without_output() == Some(true) {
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
                    // A local branch may end at its join on an advisory failure.
                    if (last.status != ExecutionStatus::Completed
                        && (callee.is_some()
                            || last.completes_root_without_output() != Some(true)
                            || last.status != ExecutionStatus::Failed))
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
                LocalFanoutStatus::Failed | LocalFanoutStatus::Cancelled => {
                    let valid = match receipt.status {
                        LocalFanoutStatus::Failed => {
                            child.status == SessionStatus::Failed
                                && child.failure_kind.is_some()
                                && child.failure_kind
                                    != Some(noko_session::FailureKind::MaxStepsExceeded)
                                && receipt.failure_kind == child.failure_kind
                        }
                        LocalFanoutStatus::Cancelled => {
                            child.status == SessionStatus::Cancelled
                                && receipt.failure_kind == child.failure_kind
                        }
                        LocalFanoutStatus::Completed | LocalFanoutStatus::Skipped => false,
                    };
                    if !valid || receipt.output.is_some() {
                        return Err(invalid());
                    }
                    for inner in journal::list_by_parent(tx, &child.session_id)? {
                        if inner.phase == noko_session::NestedInvocationPhase::Delivered
                            && !inner.is_fenced()
                        {
                            continue;
                        }
                        match session::load(tx, &inner.reservation.child_session_id) {
                            Ok(snapshot) if snapshot.status != SessionStatus::Running => {}
                            Err(StoreError::NotFound) => {}
                            Ok(_) | Err(_) => {
                                journal::require_recovery_with_reason(
                                    tx,
                                    key,
                                    "ambiguous_running_inner_child",
                                )?;
                                return Ok(None);
                            }
                        }
                        if !inner.is_fenced() {
                            journal::require_recovery_with_reason(
                                tx,
                                &inner.reservation.key,
                                "outer_child_terminalized",
                            )?;
                        }
                    }
                }
                _ => return Err(invalid()),
            }
            let bytes = receipt_bytes(receipt)?;
            journal::record_child_terminal(tx, key, &expected.root_session_id, &bytes).map(Some)
        })?
        .ok_or_else(invalid)
    }
}

/// Reject use of unfenced generic mutations for keys owned by a local wave.
pub(crate) fn reject_generic(tx: &Tx<'_>, key: &InvocationKey) -> Result<(), StoreError> {
    let exists: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_branches WHERE invocation_key=?1)",
            params![&key.0],
            |r| r.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    if exists { Err(invalid()) } else { Ok(()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_fanout_integrity_bytes_sort_embedded_values() {
        let mut object = serde_json::Map::new();
        object.insert("z".into(), 2.into());
        object.insert("a".into(), 1.into());
        let reservation = NestedReservation {
            key: InvocationKey("key".into()),
            parent_session_id: noko_session::SessionId::new("parent").unwrap(),
            source_step_execution_id: noko_session::ExecutionId::new("execution").unwrap(),
            branch_id: "branch".into(),
            kind: NestedInvocationKind::Fanout,
            child_session_id: noko_session::SessionId::new("child").unwrap(),
            metadata: object.clone().into(),
        };
        assert_eq!(
            String::from_utf8(reservation_bytes(&reservation).unwrap()).unwrap(),
            r#"{"key":"key","parentSessionId":"parent","sourceStepExecutionId":"execution","branchId":"branch","kind":"fanout","childSessionId":"child","metadata":{"a":1,"z":2}}"#
        );
        let receipt = LocalFanoutReceipt {
            status: LocalFanoutStatus::Completed,
            output: Some(object.into()),
            failure_kind: None,
            blocked_by: Vec::new(),
        };
        assert_eq!(
            String::from_utf8(receipt_bytes(&receipt).unwrap()).unwrap(),
            r#"{"status":"completed","output":{"a":1,"z":2}}"#
        );
    }
}
