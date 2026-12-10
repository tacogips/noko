//! Read the exact published join of a runner-owned local fanout wave.
use crate::{SqliteStore, journal, local_fanout, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    ExecutionId, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave, MessageDeliveryKind,
    MessageLifecycleStatus, NestedInvocationPhase, SessionId, SessionSnapshot, StoreError,
};
use noko_workflow::model::{StepId, WorkflowId};
use rusqlite::{OptionalExtension, params};
use serde_json::Value;

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}
fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

impl SqliteStore {
    /// Read only a child named by the active parent's immutable pinned wave.
    pub fn load_claimed_local_child(
        &self,
        parent: &SessionId,
        owner: &str,
        generation: &str,
        child: &SessionId,
    ) -> Result<SessionSnapshot, StoreError> {
        self.immediate_transaction(|tx| {
            let (_, current) = session::load_owned(tx, parent, owner)?.ok_or_else(invalid)?;
            crate::attempt_proof::check_claim(tx, &current, owner, generation)?;
            let rows = {
                let mut stmt = tx.connection().prepare(
                    "SELECT snapshot_json,wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1"
                ).map_err(backend)?;
                let mapped = stmt.query_map([parent.as_str()], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))).map_err(backend)?;
                mapped.collect::<Result<Vec<_>, _>>().map_err(backend)?
            };
            let mut matched = None;
            for (pinned, wave) in rows {
                let pinned: SessionSnapshot = serde_json::from_str(&pinned).map_err(backend)?;
                let wave: LocalFanoutWave = serde_json::from_str(&wave).map_err(backend)?;
                if !wave.branches.iter().any(|branch| &branch.reservation.child_session_id == child) {
                    continue;
                }
                let callee = local_fanout::wave_callee(&wave)?;
                local_fanout::validate(&pinned, &wave, callee.as_ref())?;
                if matched.is_some() || pinned != current {
                    return Err(invalid());
                }
                local_fanout::guard(tx, &current, &wave, owner, generation)?;
                matched = Some((wave, callee));
            }
            let (wave, callee) = matched.ok_or_else(invalid)?;
            let link: Option<(String, String, String)> = tx.connection().query_row(
                "SELECT parent_session_id,parent_owner,parent_execution FROM workflow_local_fanout_child_claims WHERE child_session_id=?1",
                [child.as_str()], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
            ).optional().map_err(backend)?;
            let Some(link) = link else { return Err(StoreError::NotFound) };
            if link != (parent.as_str().to_owned(), owner.to_owned(), wave.execution.as_str().to_owned()) {
                return Err(invalid());
            }
            let (_, snapshot) = session::load_owned(tx, child, owner)?.ok_or_else(invalid)?;
            if snapshot.parent_session_id.as_ref() != Some(parent)
                || snapshot.root_session_id != current.root_session_id
                || snapshot.workflow_id != *callee.as_ref().map_or(&current.workflow_id, |pin| &pin.workflow_id)
            { return Err(invalid()); }
            Ok(snapshot)
        })
    }

    /// Read the durable delivery for the exact runner-selected local wave and destination.
    pub fn read_local_fanout_join(
        &self,
        workflow: &WorkflowId,
        parent: &SessionId,
        source: &ExecutionId,
        group: &str,
        destination: &StepId,
    ) -> Result<Option<Value>, StoreError> {
        self.transaction(|tx| {
            let row: Option<(String, String)> = tx.connection().query_row(
                "SELECT snapshot_json,wave_json FROM workflow_local_fanout_waves WHERE parent_session_id=?1 AND execution_id=?2 AND group_id=?3",
                params![parent.as_str(), source.as_str(), group], |row| Ok((row.get(0)?, row.get(1)?)),
            ).optional().map_err(backend)?;
            let Some((snapshot, wave)) = row else { return Ok(None) };
            let pinned: SessionSnapshot = serde_json::from_str(&snapshot).map_err(backend)?;
            let wave: LocalFanoutWave = serde_json::from_str(&wave).map_err(backend)?;
            let callee = local_fanout::wave_callee(&wave)?;
            local_fanout::validate(&pinned, &wave, callee.as_ref())?;
            if pinned.session_id != *parent || pinned.workflow_id != *workflow || wave.execution != *source || wave.group != group || &wave.join != destination { return Err(invalid()); }
            let current = session::load(tx, parent)?;
            if current.workflow_id != *workflow { return Err(invalid()); }
            let mut branches = Vec::with_capacity(wave.branches.len());
            let mut failed_branches = Vec::new();
            for (index, branch) in wave.branches.iter().enumerate() {
                if branch.index != index { return Err(invalid()); }
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.reservation != branch.reservation || entry.is_fenced() || !matches!(entry.phase, NestedInvocationPhase::ChildTerminal | NestedInvocationPhase::Delivered) { return Err(invalid()); }
                let data = journal::hydrate(tx, &branch.reservation.key, "terminal")?;
                if entry.terminal_receipt_digest.as_deref() != Some(sha256_hex(&data).as_str()) { return Err(invalid()); }
                let receipt: LocalFanoutReceipt = serde_json::from_slice(&data).map_err(backend)?;
                let dispatch = if branch.reservation.metadata.get("dispatchVersion").is_some() { Some(crate::local_fanout_deps::dispatch(branch)?) } else { None };
                if receipt.status == LocalFanoutStatus::Completed {
                    if receipt.output.is_none() || receipt.failure_kind.is_some() { return Err(invalid()); }
                    branches.push(crate::local_fanout_publication::join_item(branch, &receipt, dispatch.as_ref()));
                } else if receipt.status == LocalFanoutStatus::Skipped {
                    if dispatch.is_none() || receipt.output.is_some() || receipt.failure_kind.is_some() || receipt.blocked_by.is_empty() { return Err(invalid()); }
                    failed_branches.push(crate::local_fanout_publication::join_item(branch, &receipt, dispatch.as_ref()));
                } else {
                    if receipt.output.is_some() { return Err(invalid()); }
                    failed_branches.push(crate::local_fanout_publication::join_item(branch, &receipt, dispatch.as_ref()));
                }
            }
            let partial = wave.failure_policy == Some(noko_workflow::fanout::FanoutFailurePolicy::CollectPartial);
            let failed = current.status == noko_session::SessionStatus::Failed
                && current.failure_kind == Some(noko_session::FailureKind::FanoutDispatchFailed);
            let identity = serde_json::to_vec(&(parent.as_str(), source.as_str(), group)).map_err(backend)?;
            let message_id = format!("fanout-join-{}", sha256_hex(&identity));
            // Change evidence is host-observed data held only by the delivery itself.
            let evidence = current.messages.iter()
                .find(|message| message.communication_id.as_str() == message_id)
                .and_then(|message| message.payload.pointer("/fanoutJoin/changeEvidence"));
            let should_fail = crate::local_fanout_publication::join_fails(branches.len(), failed_branches.len(), partial, evidence);
            if failed != should_fail { return Err(invalid()); }
            // A failed cross-workflow call has no delivery to read.
            if failed && crate::local_fanout_publication::cross_workflow_call(&wave).is_some() { return Ok(None); }
            let envelope = crate::local_fanout_publication::join_envelope(
                &wave, branches, failed_branches, failed, partial, evidence,
            );
            if !current.messages.iter().any(|message| {
                message.communication_id.as_str() == message_id
                    && message.source_step_execution_id == *source
                    && &message.to_step_id == destination
                    && message.lifecycle_status == MessageLifecycleStatus::Delivered
                    && message.delivery_kind == MessageDeliveryKind::Direct
                    && message.payload == envelope
            }) { return Err(invalid()); }
            Ok(envelope.get("fanoutJoin").cloned())
        })
    }
}
