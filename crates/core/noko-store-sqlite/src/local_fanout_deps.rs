//! Dependency barriers and terminal receipts for pinned local waves.
use crate::{SqliteStore, Tx, journal, local_fanout, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    InvocationKey, LocalFanoutDispatch, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave,
    NestedInvocation, NestedInvocationPhase, SessionSnapshot, SessionStatus, StoreError,
};
use noko_workflow::fanout::FanoutFailurePolicy;
use rusqlite::params;

const HOLD_CLAIM_SQL: &str = "UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL \
    WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4 \
    AND EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?2 AND attempt_id=?4 AND settled=1) \
    AND NOT EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0)";

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}
fn backend(e: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(e.to_string())
}

pub(crate) fn receipt(
    tx: &Tx<'_>,
    key: &InvocationKey,
) -> Result<Option<LocalFanoutReceipt>, StoreError> {
    let entry = journal::load(tx, key)?.ok_or_else(invalid)?;
    if entry.phase != NestedInvocationPhase::ChildTerminal {
        return Ok(None);
    }
    let bytes = journal::hydrate(tx, key, "terminal")?;
    let digest = entry
        .terminal_receipt_digest
        .as_deref()
        .ok_or_else(invalid)?;
    if digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || digest != sha256_hex(&bytes)
    {
        return Err(invalid());
    }
    serde_json::from_slice(&bytes).map(Some).map_err(backend)
}
pub(crate) fn dispatch(
    branch: &noko_session::LocalFanoutBranch,
) -> Result<LocalFanoutDispatch, StoreError> {
    LocalFanoutDispatch::from_metadata(&branch.reservation.metadata)
}
pub(crate) fn child_absent(
    tx: &Tx<'_>,
    key: &InvocationKey,
    child: &noko_session::SessionId,
) -> Result<bool, StoreError> {
    let exists: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_children WHERE invocation_key=?1)",
            [&key.0],
            |r| r.get(0),
        )
        .map_err(backend)?;
    if exists {
        return Ok(false);
    }
    match session::load(tx, child) {
        Err(StoreError::NotFound) => Ok(true),
        Ok(_) => Ok(false),
        Err(e) => Err(e),
    }
}
fn setup(
    tx: &Tx<'_>,
    expected: &SessionSnapshot,
    wave: &LocalFanoutWave,
    owner: &str,
    generation: &str,
) -> Result<(), StoreError> {
    local_fanout::guard(tx, expected, wave, owner, generation)?;
    local_fanout::pinned(tx, expected, wave)
}
impl SqliteStore {
    pub(crate) fn verify_local_wave(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            setup(tx, expected, wave, owner, generation)?;
            let callee = local_fanout::wave_callee(wave)?;
            local_fanout::verify_prepared_wave(tx, wave, callee.as_ref())
        })
    }
    pub(crate) fn read_local_receipts(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<Vec<(InvocationKey, LocalFanoutReceipt)>, StoreError> {
        self.immediate_transaction(|tx| {
            setup(tx, expected, wave, owner, generation)?;
            let mut result = Vec::new();
            for branch in &wave.branches {
                if let Some(value) = receipt(tx, &branch.reservation.key)? {
                    result.push((branch.reservation.key.clone(), value));
                }
            }
            Ok(result)
        })
    }
    pub(crate) fn skip_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        value: &LocalFanoutReceipt,
        owner: &str,
        generation: &str,
    ) -> Result<NestedInvocation, StoreError> {
        self.immediate_transaction(|tx| {
            setup(tx, expected, wave, owner, generation)?;
            let branch = wave
                .branches
                .iter()
                .find(|b| &b.reservation.key == key)
                .ok_or_else(invalid)?;
            if value.status != LocalFanoutStatus::Skipped
                || value.output.is_some()
                || value.failure_kind.is_some()
                || value.blocked_by.is_empty()
                || !child_absent(tx, key, &branch.reservation.child_session_id)?
            {
                return Err(invalid());
            }
            let own = dispatch(branch)?;
            let mut fail_fast = false;
            let mut blockers = std::collections::HashSet::new();
            for other in &wave.branches {
                if let Some(r) = receipt(tx, &other.reservation.key)? {
                    if matches!(
                        r.status,
                        LocalFanoutStatus::Failed | LocalFanoutStatus::Cancelled
                    ) {
                        fail_fast = true;
                    }
                    if r.status != LocalFanoutStatus::Completed {
                        blockers.insert(dispatch(other)?.branch_id);
                    }
                }
            }
            if !value.blocked_by.iter().all(|id| blockers.contains(id))
                || (!(wave.failure_policy.unwrap_or(FanoutFailurePolicy::FailFast)
                    == FanoutFailurePolicy::FailFast
                    && fail_fast)
                    && !value
                        .blocked_by
                        .iter()
                        .all(|id| own.depends_on.contains(id)))
            {
                return Err(invalid());
            }
            let bytes = serde_json::to_vec(value).map_err(backend)?;
            journal::record_child_terminal(tx, key, &expected.root_session_id, &bytes)
        })
    }
    pub(crate) fn fence_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        reason: &str,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            setup(tx, expected, wave, owner, generation)?;
            for branch in &wave.branches {
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.phase != NestedInvocationPhase::ChildTerminal {
                    journal::require_recovery_with_reason(tx, &branch.reservation.key, reason)?;
                }
            }
            Ok(())
        })
    }
    pub(crate) fn hold_local(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            setup(tx, expected, wave, owner, generation)?;
            for branch in &wave.branches {
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.is_fenced() {
                    return Err(invalid());
                }
                if entry.phase == NestedInvocationPhase::ChildTerminal {
                    receipt(tx, &branch.reservation.key)?;
                    continue;
                }
                match session::load(tx, &branch.reservation.child_session_id) {
                    Ok(child) if child.status == SessionStatus::Suspended => continue,
                    Err(StoreError::NotFound)
                        if child_absent(
                            tx,
                            &branch.reservation.key,
                            &branch.reservation.child_session_id,
                        )? => {}
                    Ok(_) | Err(StoreError::NotFound) => return Err(invalid()),
                    Err(e) => return Err(e),
                }
                let current = dispatch(branch)?;
                let mut blocked = false;
                for dep in &current.depends_on {
                    let other = wave
                        .branches
                        .iter()
                        .find(|b| dispatch(b).is_ok_and(|d| d.branch_id == *dep))
                        .ok_or_else(invalid)?;
                    match receipt(tx, &other.reservation.key)? {
                        Some(r) if r.status == LocalFanoutStatus::Completed => {}
                        Some(_) => return Err(invalid()),
                        None => match session::load(tx, &other.reservation.child_session_id) {
                            Ok(child) if child.status != SessionStatus::Suspended => {
                                return Err(invalid());
                            }
                            Ok(_) | Err(StoreError::NotFound) => blocked = true,
                            Err(e) => return Err(e),
                        },
                    }
                }
                if !blocked {
                    return Err(invalid());
                }
            }
            let changed = tx
                .connection()
                .execute(
                    HOLD_CLAIM_SQL,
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
