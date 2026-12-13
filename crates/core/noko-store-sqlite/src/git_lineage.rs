//! Owner-bound Git lineage. No operation here performs Git effects.
use crate::{SqliteStore, Tx, attempt_proof, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    ExecutionId, ExecutionStatus, GitAttemptRecord, GitAttemptRequest, GitDisposition,
    GitFinalizationReceipt, GitLineageError as Error, SessionId, SessionSnapshot, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_git_attempts (
 session_id TEXT NOT NULL, execution_id TEXT NOT NULL, owner TEXT NOT NULL,
 workflow_id TEXT NOT NULL, step_id TEXT NOT NULL, node_id TEXT NOT NULL,
 route TEXT NOT NULL CHECK(route IN ('commit','push','publish')), chain_id TEXT NOT NULL,
 ordinal INTEGER NOT NULL CHECK(ordinal>=1), predecessor_execution_id TEXT,
 capability_digest TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('staged','committed','replayed','no_effect','stopped_unknown','ambiguous')),
 receipt_json BLOB, receipt_digest TEXT, journal_key TEXT,
 PRIMARY KEY(session_id,execution_id), UNIQUE(session_id,chain_id,ordinal));
CREATE UNIQUE INDEX IF NOT EXISTS workflow_git_one_staged ON workflow_git_attempts(session_id,step_id,route) WHERE state='staged';
CREATE UNIQUE INDEX IF NOT EXISTS workflow_git_one_effect ON workflow_git_attempts(session_id,route,journal_key) WHERE state='committed';
CREATE TRIGGER IF NOT EXISTS workflow_git_attempt_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_git_attempts WHERE session_id=OLD.session_id; END;
";
fn backend(e: impl std::fmt::Display) -> Error {
    Error::Store(StoreError::Backend(e.to_string()))
}
fn valid_digest(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn chain(request: &GitAttemptRequest) -> String {
    let mut bytes = Vec::new();
    for part in [
        request.session_id.as_str(),
        &request.workflow_id,
        &request.step_id,
        request.route.as_str(),
        request.execution_id.as_str(),
    ] {
        bytes.extend_from_slice(&(part.len() as u64).to_be_bytes());
        bytes.extend_from_slice(part.as_bytes());
    }
    sha256_hex(&bytes)
}
fn check_binding(snapshot: &SessionSnapshot, r: &GitAttemptRequest) -> Result<(), Error> {
    if snapshot.recovery_lineage.is_some() {
        return Err(Error::InvocationConflict);
    }
    check_execution_binding(snapshot, r)
}
/// [`check_binding`] without the lineage refusal: an adopted recovery records its
/// resume lineage on the same session before it settles the adopted attempt.
fn check_execution_binding(snapshot: &SessionSnapshot, r: &GitAttemptRequest) -> Result<(), Error> {
    let Some(last) = snapshot.executions.last() else {
        return Err(Error::InvocationConflict);
    };
    if snapshot.workflow_id.as_str() != r.workflow_id
        || snapshot.session_id != r.session_id
        || last.execution_id != r.execution_id
        || last.step_id.as_str() != r.step_id
        || last.node_id.as_str() != r.node_id
        || last.status != ExecutionStatus::Running
        || last.imported_from().is_some()
        || !valid_digest(&r.capability_digest)
    {
        return Err(Error::InvocationConflict);
    }
    Ok(())
}
fn owned(tx: &Tx<'_>, r: &GitAttemptRequest, owner: &str) -> Result<SessionSnapshot, Error> {
    let (_, snap) =
        session::load_owned(tx, &r.session_id, owner)?.ok_or(Error::InvocationConflict)?;
    check_binding(&snap, r)?;
    let claimed: bool = tx
        .connection()
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
            params![r.session_id.as_str()],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    if claimed {
        return Err(Error::Unsupported);
    }
    Ok(snap)
}
/// The claim rule of the predecessor read, without a caller generation: a claimed
/// session needs the active claim of this execution, an unclaimed one no live claim.
fn check_dispatch_claim(tx: &Tx<'_>, r: &GitAttemptRequest, owner: &str) -> Result<(), Error> {
    let bound: bool = tx
        .connection()
        .query_row(
            "SELECT CASE WHEN EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1) THEN EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND phase='active' AND execution_id=?3) ELSE NOT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase IN ('reserved','active')) END",
            params![r.session_id.as_str(), owner, r.execution_id.as_str()],
            |row| row.get::<_, i64>(0).map(|v| v != 0),
        )
        .map_err(backend)?;
    if !bound {
        return Err(Error::InvocationConflict);
    }
    Ok(())
}
fn predecessors(
    tx: &Tx<'_>,
    r: &GitAttemptRequest,
    chain_id: &str,
    ordinal: u32,
) -> Result<Vec<ExecutionId>, Error> {
    let mut stmt = tx.connection().prepare("SELECT execution_id FROM workflow_git_attempts WHERE session_id=?1 AND chain_id=?2 AND ordinal<?3 ORDER BY ordinal DESC").map_err(backend)?;
    let rows = stmt
        .query_map(params![r.session_id.as_str(), chain_id, ordinal], |row| {
            row.get::<_, String>(0)
        })
        .map_err(backend)?;
    rows.map(|row| ExecutionId::new(row.map_err(backend)?).map_err(backend))
        .collect()
}
/// Stage and reserve atomically within the caller's transaction.
fn stage_inner(tx: &Tx<'_>, r: &GitAttemptRequest, owner: &str) -> Result<GitAttemptRecord, Error> {
    let snap = owned(tx, r, owner)?;
    stage_record(tx, r, owner, &snap, true)
}
/// Apply the lineage rules and insert the staged row. `reserve` is false when a
/// session claim has already reserved the proof of this exact execution.
fn stage_record(
    tx: &Tx<'_>,
    r: &GitAttemptRequest,
    owner: &str,
    snap: &SessionSnapshot,
    reserve: bool,
) -> Result<GitAttemptRecord, Error> {
    let latest: Option<(String,String,u32,String,String)> = tx.connection().query_row("SELECT execution_id,chain_id,ordinal,state,capability_digest FROM workflow_git_attempts WHERE session_id=?1 AND step_id=?2 AND route=?3 ORDER BY rowid DESC LIMIT 1", params![r.session_id.as_str(),r.step_id,r.route.as_str()], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?,row.get(4)?))).optional().map_err(backend)?;
    let (chain_id, ordinal, predecessor) = match latest {
        Some((id, c, n, state, digest)) if state == "no_effect" || state == "stopped_unknown" => {
            if digest != r.capability_digest {
                return Err(Error::CapabilityDrift);
            }
            (
                c,
                n.checked_add(1).ok_or(Error::InvocationConflict)?,
                Some(id),
            )
        }
        Some((_, _, _, state, _)) if state == "staged" => return Err(Error::InvocationConflict),
        Some((_, _, _, state, _)) if state == "ambiguous" => return Err(Error::Ambiguous),
        Some((id, _, _, _, _)) => {
            if !snap
                .executions
                .iter()
                .any(|e| e.execution_id.as_str() == id && e.status == ExecutionStatus::Completed)
            {
                return Err(Error::Unresolved);
            }
            (chain(r), 1, None)
        }
        None => (chain(r), 1, None),
    };
    for e in &snap.executions[..snap.executions.len() - 1] {
        if e.step_id.as_str() == r.step_id && e.status != ExecutionStatus::Completed {
            let authorized: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_git_attempts WHERE session_id=?1 AND execution_id=?2 AND chain_id=?3 AND state IN ('no_effect','stopped_unknown'))", params![r.session_id.as_str(),e.execution_id.as_str(),chain_id], |row| row.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
            if !authorized {
                return Err(Error::Unresolved);
            }
        }
    }
    if reserve {
        attempt_proof::reserve(tx, &r.session_id, owner, &r.execution_id)?;
    }
    tx.connection().execute("INSERT INTO workflow_git_attempts(session_id,execution_id,owner,workflow_id,step_id,node_id,route,chain_id,ordinal,predecessor_execution_id,capability_digest,state) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,'staged')",params![r.session_id.as_str(),r.execution_id.as_str(),owner,r.workflow_id,r.step_id,r.node_id,r.route.as_str(),chain_id,ordinal,predecessor,r.capability_digest]).map_err(backend)?;
    Ok(GitAttemptRecord {
        binding: r.clone(),
        predecessors: predecessors(tx, r, &chain_id, ordinal)?,
        commit_predecessor: None,
        chain_id,
        ordinal,
    })
}
/// Stage and proof reservation share a savepoint, even inside a caller-owned transaction.
pub fn stage(tx: &Tx<'_>, r: &GitAttemptRequest, owner: &str) -> Result<GitAttemptRecord, Error> {
    savepoint(tx, "noko_git_stage", || stage_inner(tx, r, owner))
}
/// Stage under the exact active generation that transferred this execution. The
/// lineage rules are those of [`stage`]; only the fence differs.
pub(crate) fn stage_claimed(
    tx: &Tx<'_>,
    r: &GitAttemptRequest,
    owner: &str,
    generation: &str,
) -> Result<GitAttemptRecord, Error> {
    savepoint(tx, "noko_git_stage_claimed", || {
        let (_, snap) =
            session::load_owned(tx, &r.session_id, owner)?.ok_or(Error::InvocationConflict)?;
        check_binding(&snap, r)?;
        attempt_proof::check_claim(tx, &snap, owner, generation)?;
        let active: bool = tx
            .connection()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_session_claims c JOIN workflow_attempt_proofs p ON p.session_id=c.session_id AND p.owner=c.owner AND p.attempt_id=c.execution_id WHERE c.session_id=?1 AND c.owner=?2 AND c.generation=?3 AND c.phase='active' AND c.execution_id=?4 AND p.settled=0)",
                params![r.session_id.as_str(), owner, generation, r.execution_id.as_str()],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            )
            .map_err(backend)?;
        if !active {
            return Err(Error::InvocationConflict);
        }
        stage_record(tx, r, owner, &snap, false)
    })
}
/// Settle a record staged by [`stage_claimed`]. Every disposition settles, as for
/// an unclaimed attempt; the claim stays active until the step is published.
pub(crate) fn settle_claimed(
    tx: &Tx<'_>,
    record: &GitAttemptRecord,
    owner: &str,
    expected: &SessionSnapshot,
    next: &SessionSnapshot,
    disposition: &GitDisposition,
    generation: &str,
) -> Result<(), Error> {
    savepoint(tx, "noko_git_settle_claimed", || {
        check_binding(expected, &record.binding)?;
        settle_inner(
            tx,
            record,
            owner,
            expected,
            next,
            disposition,
            Some(generation),
        )
    })
}
fn savepoint<T>(tx: &Tx<'_>, name: &str, f: impl FnOnce() -> Result<T, Error>) -> Result<T, Error> {
    tx.connection()
        .execute_batch(&format!("SAVEPOINT {name}"))
        .map_err(backend)?;
    match f() {
        Ok(value) => {
            tx.connection()
                .execute_batch(&format!("RELEASE {name}"))
                .map_err(backend)?;
            Ok(value)
        }
        Err(error) => {
            tx.connection()
                .execute_batch(&format!("ROLLBACK TO {name}; RELEASE {name}"))
                .map_err(backend)?;
            Err(error)
        }
    }
}
/// Recover only the exact staged execution with an unsettled proof.
///
/// A run launched under a claim may be re-entered too: its stale claim generation
/// is fenced by [`adopt_recovery`] under the host execution lock.
pub fn reentry(tx: &Tx<'_>, r: &GitAttemptRequest, owner: &str) -> Result<GitAttemptRecord, Error> {
    let (_, snap) =
        session::load_owned(tx, &r.session_id, owner)?.ok_or(Error::InvocationConflict)?;
    check_binding(&snap, r)?;
    reentry_record(tx, r, owner)
}
fn reentry_record(
    tx: &Tx<'_>,
    r: &GitAttemptRequest,
    owner: &str,
) -> Result<GitAttemptRecord, Error> {
    let row: Option<(String,u32)> = tx.connection().query_row("SELECT chain_id,ordinal FROM workflow_git_attempts g WHERE session_id=?1 AND execution_id=?2 AND owner=?3 AND workflow_id=?4 AND step_id=?5 AND node_id=?6 AND route=?7 AND capability_digest=?8 AND state='staged' AND EXISTS(SELECT 1 FROM workflow_attempt_proofs p WHERE p.session_id=g.session_id AND p.attempt_id=g.execution_id AND p.owner=g.owner AND p.settled=0)",params![r.session_id.as_str(),r.execution_id.as_str(),owner,r.workflow_id,r.step_id,r.node_id,r.route.as_str(),r.capability_digest],|row| Ok((row.get(0)?,row.get(1)?))).optional().map_err(backend)?;
    let (chain_id, ordinal) = row.ok_or(Error::Unresolved)?;
    Ok(GitAttemptRecord {
        binding: r.clone(),
        predecessors: predecessors(tx, r, &chain_id, ordinal)?,
        commit_predecessor: None,
        chain_id,
        ordinal,
    })
}
/// Settle an exact staged record, proof and snapshot in the caller's transaction.
fn settle_inner(
    tx: &Tx<'_>,
    record: &GitAttemptRecord,
    owner: &str,
    expected: &SessionSnapshot,
    next: &SessionSnapshot,
    disposition: &GitDisposition,
    generation: Option<&str>,
) -> Result<(), Error> {
    let r = &record.binding;
    let actual = if let Some(generation) = generation {
        attempt_proof::check_claim(tx, expected, owner, generation)?;
        check_execution_binding(expected, r)?;
        reentry_record(tx, r, owner)?
    } else {
        reentry(tx, r, owner)?
    };
    // The predecessor is an ephemeral authenticated read, not part of the staged row.
    let mut durable_record = record.clone();
    durable_record.commit_predecessor = None;
    if actual != durable_record
        || (generation.is_none() && owned(tx, r, owner)? != *expected)
        || next.session_id != r.session_id
    {
        return Err(Error::InvocationConflict);
    }
    if expected.executions.len() != next.executions.len()
        || expected
            .executions
            .iter()
            .zip(&next.executions)
            .any(|(a, b)| a.execution_id != r.execution_id && a != b)
        || expected.workflow_id != next.workflow_id
        || expected.root_session_id != next.root_session_id
        || expected.parent_session_id != next.parent_session_id
        || expected.recovery_lineage != next.recovery_lineage
    {
        return Err(Error::InvocationConflict);
    }
    let result = next
        .executions
        .iter()
        .find(|e| e.execution_id == r.execution_id)
        .ok_or(Error::InvocationConflict)?;
    if result.step_id.as_str() != r.step_id || result.node_id.as_str() != r.node_id {
        return Err(Error::InvocationConflict);
    }
    if matches!(
        disposition,
        GitDisposition::Committed { .. } | GitDisposition::Replayed { .. }
    ) && (result.accepted_output.is_none() || result.pending_route_publication().is_none())
    {
        return Err(Error::InvocationConflict);
    }
    let (state, receipt) = match disposition {
        GitDisposition::Committed { receipt } => ("committed", Some(receipt)),
        GitDisposition::Replayed { receipt, from } => {
            if !record.predecessors.contains(from)
                || receipt.binding_execution_id.as_ref() != Some(from)
            {
                return Err(Error::InvocationConflict);
            }
            let foreign: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_git_attempts WHERE session_id=?1 AND route=?2 AND journal_key=?3 AND state='committed' AND chain_id<>?4)", params![r.session_id.as_str(),r.route.as_str(),receipt.journal_key,record.chain_id], |row| row.get::<_, i64>(0).map(|v| v != 0)).map_err(backend)?;
            if foreign {
                return Err(Error::InvocationConflict);
            }
            let prior: Option<Vec<u8>> = tx.connection().query_row("SELECT receipt_json FROM workflow_git_attempts WHERE session_id=?1 AND chain_id=?2 AND state='committed'",params![r.session_id.as_str(),record.chain_id],|row| row.get(0)).optional().map_err(backend)?;
            if let Some(prior) = prior {
                let original: GitFinalizationReceipt =
                    serde_json::from_slice(&prior).map_err(backend)?;
                if original.journal_key != receipt.journal_key
                    || original.journal_digest != receipt.journal_digest
                {
                    return Err(Error::InvocationConflict);
                }
            }
            ("replayed", Some(receipt))
        }
        GitDisposition::NoEffect => ("no_effect", None),
        GitDisposition::StoppedUnknown => ("stopped_unknown", None),
        GitDisposition::Ambiguous => ("ambiguous", None),
    };
    if receipt.is_some_and(|v| {
        v.route != r.route
            || v.journal_key.is_empty()
            || v.operation_token.is_empty()
            || !valid_digest(&v.journal_digest)
    }) {
        return Err(Error::InvocationConflict);
    }
    if let Some(receipt) = receipt
        && (result
            .accepted_output
            .as_ref()
            .is_some_and(|value| leaks_token(value, &receipt.operation_token))
            || result
                .pending_route_publication()
                .as_ref()
                .is_some_and(|value| leaks_token(value, &receipt.operation_token)))
    {
        return Err(Error::InvocationConflict);
    }
    let bytes = receipt
        .map(serde_json::to_vec)
        .transpose()
        .map_err(backend)?;
    let receipt_digest = bytes.as_ref().map(|value| sha256_hex(value));
    let changed=tx.connection().execute("UPDATE workflow_git_attempts SET state=?4,receipt_json=?5,receipt_digest=?6,journal_key=?7 WHERE session_id=?1 AND execution_id=?2 AND owner=?3 AND state='staged'",params![r.session_id.as_str(),r.execution_id.as_str(),owner,state,bytes,receipt_digest,receipt.map(|v| &v.journal_key)]).map_err(backend)?;
    if changed != 1 {
        return Err(Error::InvocationConflict);
    }
    if let Some(generation) = generation {
        let changed = tx.connection().execute("UPDATE workflow_attempt_proofs SET settled=1 WHERE session_id=?1 AND owner=?2 AND attempt_id=?3 AND settled=0 AND EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?4 AND phase='active' AND execution_id=?3)", params![r.session_id.as_str(), owner, r.execution_id.as_str(), generation]).map_err(backend)?;
        if changed != 1 {
            return Err(Error::InvocationConflict);
        }
        session::save_claimed_authorized_with_stored(
            tx,
            next,
            Some(expected),
            next.status == noko_session::SessionStatus::Cancelled,
            None,
        )?;
    } else {
        attempt_proof::settle(tx, &r.session_id, owner, &r.execution_id)?;
        session::save_with_cancellation_settlement(
            tx,
            next,
            next.status == noko_session::SessionStatus::Cancelled,
        )?;
    }
    Ok(())
}
fn leaks_token(value: &serde_json::Value, token: &str) -> bool {
    match value {
        serde_json::Value::String(value) => value.contains(token),
        serde_json::Value::Array(values) => values.iter().any(|v| leaks_token(v, token)),
        serde_json::Value::Object(values) => values.iter().any(|(key, value)| {
            key == "runtime_finalization_token"
                || key == "runtimeFinalizationToken"
                || key.contains(token)
                || leaks_token(value, token)
        }),
        _ => false,
    }
}
/// Settle the record, proof and snapshot under one savepoint.
pub fn settle(
    tx: &Tx<'_>,
    record: &GitAttemptRecord,
    owner: &str,
    expected: &SessionSnapshot,
    next: &SessionSnapshot,
    disposition: &GitDisposition,
) -> Result<(), Error> {
    savepoint(tx, "noko_git_settle", || {
        settle_inner(tx, record, owner, expected, next, disposition, None)
    })
}
/// Adopt the exact legacy Commit proof after the host has exclusively locked the root.
/// The caller must authenticate the source and capability before invoking this operation.
pub fn adopt_recovery(
    tx: &Tx<'_>,
    record: &GitAttemptRecord,
    expected: &SessionSnapshot,
    owner: &str,
    workflow: &str,
    admission: Option<&serde_json::Value>,
    generation: &str,
) -> Result<(), Error> {
    savepoint(tx, "noko_git_adopt", || {
        let r = &record.binding;
        if generation.is_empty()
            || r.route != noko_session::GitRoute::Commit
            || expected.session_id != expected.root_session_id
            || expected.parent_session_id.is_some()
            || expected.recovery_lineage.is_some()
            || expected
                .executions
                .iter()
                .filter(|e| e.status == ExecutionStatus::Running)
                .count()
                != 1
            || admission.is_some_and(session::admission::is_work_owned)
        {
            return Err(Error::InvocationConflict);
        }
        let (name, snapshot) =
            session::load_owned(tx, &r.session_id, owner)?.ok_or(Error::InvocationConflict)?;
        if name != workflow
            || snapshot != *expected
            || session::admission::read(tx, &r.session_id)?.as_ref() != admission
            || reentry(tx, r, owner)? != *record
        {
            return Err(Error::InvocationConflict);
        }
        // A run launched under a claim already has its protocol row and a
        // stale generation of the process that is gone; the caller holds the
        // exclusive execution lock, which proves that.
        let covered: bool = tx
            .connection()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1)",
                params![r.session_id.as_str()],
                |row| row.get::<_, i64>(0).map(|v| v != 0),
            )
            .map_err(backend)?;
        if covered {
            crate::attempt_proof::fence_claims_in(tx, &r.session_id)?;
        } else {
            tx.connection()
                .execute(
                    "INSERT INTO workflow_claim_protocol(session_id,version) VALUES(?1,1)",
                    params![r.session_id.as_str()],
                )
                .map_err(backend)?;
        }
        let changed = tx.connection().execute("INSERT INTO workflow_session_claims(session_id,generation,owner,phase,execution_id) SELECT ?1,?2,?3,'active',?4 WHERE EXISTS(SELECT 1 FROM workflow_attempt_proofs WHERE session_id=?1 AND owner=?3 AND attempt_id=?4 AND settled=0) AND NOT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase IN ('reserved','active'))", params![r.session_id.as_str(),generation,owner,r.execution_id.as_str()]).map_err(backend)?;
        if changed != 1 {
            return Err(Error::InvocationConflict);
        }
        Ok(())
    })
}

/// Settle an adopted record, proof and snapshot under its exact active fence.
pub fn settle_adopted(
    tx: &Tx<'_>,
    record: &GitAttemptRecord,
    owner: &str,
    expected: &SessionSnapshot,
    next: &SessionSnapshot,
    disposition: &GitDisposition,
    generation: &str,
) -> Result<(), Error> {
    if matches!(
        disposition,
        GitDisposition::Ambiguous | GitDisposition::StoppedUnknown
    ) || (matches!(disposition, GitDisposition::NoEffect)
        && next.executions.iter().any(|e| {
            e.execution_id == record.binding.execution_id && e.status == ExecutionStatus::Running
        }))
    {
        return Err(Error::InvocationConflict);
    }
    savepoint(tx, "noko_git_settle_adopted", || {
        settle_inner(
            tx,
            record,
            owner,
            expected,
            next,
            disposition,
            Some(generation),
        )
    })
}

/// Read sealed private receipts only for the authenticated session owner.
pub fn receipts(
    tx: &Tx<'_>,
    session_id: &SessionId,
    owner: &str,
) -> Result<Vec<GitFinalizationReceipt>, Error> {
    if session::load_owned(tx, session_id, owner)?.is_none() {
        return Err(Error::InvocationConflict);
    }
    let mut stmt=tx.connection().prepare("SELECT receipt_json FROM workflow_git_attempts WHERE session_id=?1 AND owner=?2 AND state IN ('committed','replayed') ORDER BY rowid").map_err(backend)?;
    let rows = stmt
        .query_map(params![session_id.as_str(), owner], |row| {
            row.get::<_, Vec<u8>>(0)
        })
        .map_err(backend)?;
    rows.map(|row| serde_json::from_slice(&row.map_err(backend)?).map_err(backend))
        .collect()
}
impl SqliteStore {
    pub fn stage_git_attempt(
        &self,
        r: &GitAttemptRequest,
        owner: &str,
    ) -> Result<GitAttemptRecord, Error> {
        run(self, |tx| stage(tx, r, owner))
    }
    pub fn git_attempt_for_reentry(
        &self,
        r: &GitAttemptRequest,
        owner: &str,
    ) -> Result<GitAttemptRecord, Error> {
        run(self, |tx| reentry(tx, r, owner))
    }
    /// The exact staged, unsettled attempt, for a dispatch authority. Unlike a
    /// re-entry it admits claimed sessions, but only while an active claim holds
    /// this execution: a fenced claim authorizes no repository effect.
    pub fn staged_git_attempt(
        &self,
        r: &GitAttemptRequest,
        owner: &str,
    ) -> Result<GitAttemptRecord, Error> {
        run(self, |tx| {
            let (_, snap) =
                session::load_owned(tx, &r.session_id, owner)?.ok_or(Error::InvocationConflict)?;
            check_binding(&snap, r)?;
            check_dispatch_claim(tx, r, owner)?;
            reentry_record(tx, r, owner)
        })
    }
    /// Generation of the claim now executing this session; `None` if unclaimed.
    pub fn active_claim_generation(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Option<String>, Error> {
        run(self, |tx| {
            tx.connection()
                .query_row(
                    "SELECT generation FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND phase='active'",
                    params![id.as_str(), owner],
                    |row| row.get(0),
                )
                .optional()
                .map_err(backend)
        })
    }
    pub fn settle_git_attempt(
        &self,
        record: &GitAttemptRecord,
        owner: &str,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        disposition: &GitDisposition,
    ) -> Result<(), Error> {
        run(self, |tx| {
            settle(tx, record, owner, expected, next, disposition)
        })
    }
    pub fn git_finalization_receipts(
        &self,
        id: &SessionId,
        owner: &str,
    ) -> Result<Vec<GitFinalizationReceipt>, Error> {
        run(self, |tx| receipts(tx, id, owner))
    }
}
pub(crate) fn run<T>(
    store: &SqliteStore,
    f: impl FnOnce(&Tx<'_>) -> Result<T, Error>,
) -> Result<T, Error> {
    let mut failure = None;
    let result = store.immediate_transaction(|tx| match f(tx) {
        Ok(value) => Ok(value),
        Err(error) => {
            failure = Some(error);
            Err(StoreError::InvocationConflict)
        }
    });
    match failure {
        Some(error) => Err(error),
        None => result.map_err(Error::Store),
    }
}

#[cfg(test)]
#[path = "git_lineage_tests.rs"]
mod tests;

#[cfg(all(test, unix))]
#[path = "git_lineage_claim_tests.rs"]
mod claim_tests;
