//! Atomic admission and generation linkage for a pinned local child.
use crate::error::backend;
use crate::{SqliteStore, Tx, attempt_proof, journal, local_fanout, session};
use noko_session::{
    InvocationKey, LocalFanoutWave, NestedInvocationPhase, SessionId, SessionSnapshot,
    SessionStatus, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};
use std::collections::HashSet;

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}

/// Follow every ancestor link, failing closed on stale generations or cycles.
pub(crate) fn check_parent(
    tx: &Tx<'_>,
    child: &SessionId,
    generation: &str,
) -> Result<(), StoreError> {
    let mut current = child.as_str().to_owned();
    let mut current_generation = generation.to_owned();
    let mut seen = HashSet::new();
    loop {
        if !seen.insert(current.clone()) {
            return Err(invalid());
        }
        let link: Option<(String, String, String, String, String)> = tx.connection().query_row(
            "SELECT parent_session_id,parent_owner,parent_generation,parent_execution,child_generation FROM workflow_local_fanout_child_claims WHERE child_session_id=?1",
            params![&current], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?)),
        ).optional().map_err(backend)?;
        let Some((parent, owner, parent_generation, execution, child_generation)) = link else {
            return Ok(());
        };
        if child_generation != current_generation {
            return Err(invalid());
        }
        let live: bool = tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND execution_id=?4 AND phase='active')",
            params![parent, owner, parent_generation, execution], |r| r.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend)?;
        if !live {
            return Err(invalid());
        }
        current = parent;
        current_generation = parent_generation;
    }
}

pub(crate) fn reject_generic_claim(tx: &Tx<'_>, child: &SessionId) -> Result<(), StoreError> {
    let linked: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_local_fanout_child_claims WHERE child_session_id=?1)",
        params![child.as_str()], |r| r.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if linked { Err(invalid()) } else { Ok(()) }
}

/// Replace only after the prior worker has durably settled. Absence of output is
/// not evidence that the worker stopped. The caller holds the parent wave guard.
#[allow(clippy::too_many_arguments)]
fn replace_settled_child(
    tx: &Tx<'_>,
    child: &SessionId,
    owner: &str,
    parent_generation: &str,
    parent_execution: &noko_session::ExecutionId,
    child_generation: &str,
) -> Result<(), StoreError> {
    attempt_proof::require_settled(tx, child, owner)?;
    attempt_proof::fence_claims_in(tx, child)?;
    tx.connection().execute(
        "UPDATE workflow_local_fanout_child_claims SET parent_owner=?2,parent_generation=?3,parent_execution=?4,child_generation=?5 WHERE child_session_id=?1",
        params![child.as_str(), owner, parent_generation, parent_execution.as_str(), child_generation],
    ).map_err(backend)?;
    attempt_proof::insert_claim(tx, child, owner, child_generation)
}

impl SqliteStore {
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn admit_local_child(
        &self,
        expected: &SessionSnapshot,
        wave: &LocalFanoutWave,
        key: &InvocationKey,
        initial: &SessionSnapshot,
        owner: &str,
        generation: &str,
        child_generation: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout::guard(tx, expected, wave, owner, generation)?;
            local_fanout::pinned(tx, expected, wave)?;
            let branch = wave.branches.iter().find(|branch| &branch.reservation.key == key).ok_or_else(invalid)?;
            if branch.reservation.metadata.get("dispatchVersion").is_some() {
                let dispatch = crate::local_fanout_deps::dispatch(branch)?;
                if crate::local_fanout_deps::receipt(tx, key)?.is_some_and(|r| r.status == noko_session::LocalFanoutStatus::Skipped) { return Err(invalid()); }
                for dependency in &dispatch.depends_on {
                    let other = wave.branches.iter().find(|b| crate::local_fanout_deps::dispatch(b).is_ok_and(|d| d.branch_id == *dependency)).ok_or_else(invalid)?;
                    if !crate::local_fanout_deps::receipt(tx, &other.reservation.key)?.is_some_and(|r| r.status == noko_session::LocalFanoutStatus::Completed) { return Err(invalid()); }
                }
            }
            let callee = local_fanout::wave_callee(wave)?;
            if child_generation.is_empty() || initial.session_id != branch.reservation.child_session_id
                || initial.parent_session_id.as_ref() != Some(&expected.session_id)
                || initial.root_session_id != expected.root_session_id || initial.workflow_id != *callee.as_ref().map_or(&expected.workflow_id, |pin| &pin.workflow_id)
                || initial.status != SessionStatus::Created || initial.failure_kind.is_some()
                || initial.current_step_id.as_ref() != Some(callee.as_ref().map_or(&wave.entry, |pin| &pin.entry_step_id)) || (callee.is_none() && wave.entry == wave.join)
                || !initial.executions.is_empty() || !initial.messages.is_empty() || initial.recovery_lineage.is_some()
            { return Err(invalid()); }
            let bytes = serde_json::to_string(initial).map_err(backend)?;
            if bytes.len() > 16_000_000 { return Err(invalid()); }
            let stored: Option<String> = tx.connection().query_row("SELECT initial_json FROM workflow_local_fanout_children WHERE invocation_key=?1 AND parent_session_id=?2", params![key.0, expected.session_id.as_str()], |row| row.get(0)).optional().map_err(backend)?;
            let entry = journal::reserve(tx, &branch.reservation)?;
            if entry.is_fenced() { return Err(invalid()); }
            let mut admission = serde_json::json!({"entry":wave.entry,"input":wave.input,"item":branch.item,"context":wave.context});
            if let Some(pin) = &callee {
                admission["calleeDigest"] = serde_json::json!(pin.definition_digest);
                admission["calleeAuthority"] = serde_json::json!(pin.authority);
            }
            if let Some(stored) = stored {
                let stored: SessionSnapshot = serde_json::from_str(&stored).map_err(backend)?;
                if stored != *initial || session::admission::read(tx, &initial.session_id)?.as_ref() != Some(&admission) { return Err(invalid()); }
                let actual = session::load(tx, &initial.session_id)?;
                let existing: (String,String,String) = tx.connection().query_row("SELECT parent_owner,parent_generation,child_generation FROM workflow_local_fanout_child_claims WHERE child_session_id=?1", params![initial.session_id.as_str()], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(backend)?;
                if existing == (owner.to_owned(),generation.to_owned(),child_generation.to_owned()) {
                    if actual.status.is_terminal() { return Ok(actual); }
                    attempt_proof::check_claim(tx, &actual, owner, child_generation)?;
                    return Ok(actual);
                }
                if actual.status.is_terminal() || entry.phase != NestedInvocationPhase::Prepared { return Err(invalid()); }
                replace_settled_child(tx, &initial.session_id, owner, generation, &wave.execution, child_generation)?;
                return Ok(actual);
            }
            if entry.phase != NestedInvocationPhase::Prepared { return Err(invalid()); }
            let (workflow, _) = session::load_owned(tx, &expected.session_id, owner)?.ok_or_else(invalid)?;
            attempt_proof::create_claimed_in(tx, initial, owner, callee.as_ref().map_or(workflow.as_str(), |pin| pin.workflow_id.as_str()), &admission, child_generation)?;
            tx.connection().execute("INSERT INTO workflow_local_fanout_children VALUES (?1,?2,?3)", params![key.0,expected.session_id.as_str(),bytes]).map_err(backend)?;
            tx.connection().execute("INSERT INTO workflow_local_fanout_child_claims VALUES (?1,?2,?3,?4,?5,?6)", params![initial.session_id.as_str(),expected.session_id.as_str(),owner,generation,wave.execution.as_str(),child_generation]).map_err(backend)?;
            Ok(initial.clone())
        })
    }
}
