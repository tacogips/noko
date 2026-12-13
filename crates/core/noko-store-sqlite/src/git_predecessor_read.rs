//! Read-only binding between an active transport and a settled Commit delivery.
use crate::{SqliteStore, Tx, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    ExecutionStatus, GitCommitPredecessorReceipt, GitCommitPredecessorRequest,
    GitFinalizationReceipt, GitLineageError, GitRoute, MessageDeliveryKind, MessageLifecycleStatus,
    SessionStatus, StoreError,
};
use noko_sqlitex::turso::{OptionalExtension, params};

fn backend(error: impl std::fmt::Display) -> GitLineageError {
    GitLineageError::Store(StoreError::Backend(error.to_string()))
}

/// Return a receipt only when the persisted direct delivery proves its exact settlement.
pub fn read(
    tx: &Tx<'_>,
    request: &GitCommitPredecessorRequest,
    owner: &str,
) -> Result<Option<GitCommitPredecessorReceipt>, GitLineageError> {
    let r = &request.transport;
    if !matches!(r.route, GitRoute::Push | GitRoute::Publish) {
        return Ok(None);
    }
    let Some((_, snapshot)) = session::load_owned(tx, &r.session_id, owner)? else {
        return Ok(None);
    };
    let Some(active) = snapshot.executions.last() else {
        return Ok(None);
    };
    if snapshot.session_id != r.session_id
        || snapshot.workflow_id.as_str() != r.workflow_id
        || snapshot.status != SessionStatus::Running
        || snapshot.current_step_id.as_ref() != Some(&active.step_id)
        || active.execution_id != r.execution_id
        || active.step_id.as_str() != r.step_id
        || active.node_id.as_str() != r.node_id
        || active.status != ExecutionStatus::Running
        || active.imported_from().is_some()
        || snapshot.recovery_lineage.is_some()
    {
        return Ok(None);
    }
    let claim_bound: bool = tx.connection().query_row(
        "SELECT CASE WHEN EXISTS(SELECT 1 FROM workflow_claim_protocol WHERE session_id=?1) THEN EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4) ELSE ?3 IS NULL AND NOT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND phase IN ('reserved','active')) END",
        params![r.session_id.as_str(), owner, request.claim_generation, r.execution_id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !claim_bound {
        return Ok(None);
    }
    // The route is authenticated by the transport reservation, not by caller text alone.
    let reserved: bool = tx.connection().query_row(
        "SELECT EXISTS(SELECT 1 FROM workflow_git_attempts g JOIN workflow_attempt_proofs p ON p.session_id=g.session_id AND p.attempt_id=g.execution_id AND p.owner=g.owner WHERE g.session_id=?1 AND g.owner=?2 AND g.workflow_id=?3 AND g.step_id=?4 AND g.node_id=?5 AND g.execution_id=?6 AND g.route=?7 AND g.capability_digest=?8 AND g.state='staged' AND p.settled=0)",
        params![r.session_id.as_str(), owner, r.workflow_id, r.step_id, r.node_id, r.execution_id.as_str(), r.route.as_str(), r.capability_digest], |row| row.get::<_, i64>(0).map(|v| v != 0),
    ).map_err(backend)?;
    if !reserved {
        return Ok(None);
    }
    let mut delivered = snapshot.messages.iter().filter(|m| {
        m.to_step_id == active.step_id && m.lifecycle_status == MessageLifecycleStatus::Delivered
    });
    let Some(message) = delivered.next() else {
        return Ok(None);
    };
    if delivered.next().is_some()
        || message.delivery_kind != MessageDeliveryKind::Direct
        || message.communication_id != request.communication_id
        || message.from_step_id.as_str() != request.commit_step_id
        || message.source_step_execution_id != request.commit_execution_id
    {
        return Ok(None);
    }
    let mut sources = snapshot.executions[..snapshot.executions.len() - 1]
        .iter()
        .enumerate()
        .filter(|(_, e)| e.execution_id == request.commit_execution_id);
    let Some((source_index, source)) = sources.next() else {
        return Ok(None);
    };
    if sources.next().is_some()
        || source.step_id.as_str() != request.commit_step_id
        || source.node_id.as_str() != request.commit_node_id
        || source.status != ExecutionStatus::Completed
        || source.imported_from().is_some()
        || source.accepted_output.as_ref() != Some(&message.payload)
    {
        return Ok(None);
    }
    // Between the Commit delivery and this execution, only settled attempts in
    // this transport retry chain may occur. A retry is not the Commit source.
    for prior in &snapshot.executions[source_index + 1..snapshot.executions.len() - 1] {
        let retry: bool = tx.connection().query_row(
            "SELECT EXISTS(SELECT 1 FROM workflow_git_attempts g JOIN workflow_git_attempts current ON current.session_id=g.session_id AND current.chain_id=g.chain_id JOIN workflow_attempt_proofs p ON p.session_id=g.session_id AND p.attempt_id=g.execution_id AND p.owner=g.owner WHERE current.session_id=?1 AND current.execution_id=?2 AND g.execution_id=?3 AND g.owner=?4 AND g.workflow_id=?5 AND g.step_id=?6 AND g.node_id=?7 AND g.route=?8 AND g.ordinal<current.ordinal AND g.state IN ('no_effect','stopped_unknown') AND p.settled=1)",
            params![r.session_id.as_str(), r.execution_id.as_str(), prior.execution_id.as_str(), owner, r.workflow_id, r.step_id, r.node_id, r.route.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
        ).map_err(backend)?;
        if !retry
            || prior.step_id.as_str() != r.step_id
            || prior.node_id.as_str() != r.node_id
            || prior.status == ExecutionStatus::Running
            || prior.imported_from().is_some()
        {
            return Ok(None);
        }
    }
    let row: Option<(Vec<u8>, String, String)> = tx.connection().query_row(
        "SELECT g.receipt_json,g.receipt_digest,g.journal_key FROM workflow_git_attempts g JOIN workflow_attempt_proofs p ON p.session_id=g.session_id AND p.attempt_id=g.execution_id AND p.owner=g.owner WHERE g.session_id=?1 AND g.owner=?2 AND g.workflow_id=?3 AND g.step_id=?4 AND g.node_id=?5 AND g.execution_id=?6 AND g.route='commit' AND g.state IN ('committed','replayed') AND p.settled=1",
        params![r.session_id.as_str(), owner, r.workflow_id, request.commit_step_id, request.commit_node_id, request.commit_execution_id.as_str()],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    ).optional().map_err(backend)?;
    let Some((bytes, digest, journal_key)) = row else {
        return Ok(None);
    };
    if sha256_hex(&bytes) != digest {
        return Ok(None);
    }
    let receipt: GitFinalizationReceipt = match serde_json::from_slice(&bytes) {
        Ok(receipt) => receipt,
        Err(_) => return Ok(None),
    };
    if receipt.route != GitRoute::Commit || receipt.journal_key != journal_key {
        return Ok(None);
    }
    Ok(Some(GitCommitPredecessorReceipt {
        settlement_execution_id: source.execution_id.clone(),
        settlement_step_id: source.step_id.to_string(),
        receipt,
    }))
}

impl SqliteStore {
    /// Read the Commit delivery under the authenticated owner and a consistent transaction.
    pub fn git_commit_predecessor_receipt(
        &self,
        request: &GitCommitPredecessorRequest,
        owner: &str,
    ) -> Result<Option<GitCommitPredecessorReceipt>, GitLineageError> {
        let mut failure = None;
        let result = self.transaction(|tx| match read(tx, request, owner) {
            Ok(value) => Ok(value),
            Err(error) => {
                failure = Some(error);
                Err(StoreError::InvocationConflict)
            }
        });
        match failure {
            Some(error) => Err(error),
            None => result.map_err(GitLineageError::Store),
        }
    }
}
