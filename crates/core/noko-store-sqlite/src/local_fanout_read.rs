//! Read the exact published join of a runner-owned local fanout wave.
use crate::{SqliteStore, journal, local_fanout, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    ExecutionId, LocalFanoutReceipt, LocalFanoutStatus, LocalFanoutWave, MessageDeliveryKind,
    MessageLifecycleStatus, NestedInvocationPhase, SessionId, SessionSnapshot, StoreError,
};
use noko_workflow::model::{StepId, WorkflowId};
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};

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
                local_fanout::validate(&pinned, &wave)?;
                if matched.is_some() || pinned != current {
                    return Err(invalid());
                }
                local_fanout::guard(tx, &current, &wave, owner, generation)?;
                matched = Some(wave);
            }
            let wave = matched.ok_or_else(invalid)?;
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
                || snapshot.workflow_id != current.workflow_id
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
            local_fanout::validate(&pinned, &wave)?;
            if pinned.session_id != *parent || pinned.workflow_id != *workflow || wave.execution != *source || wave.group != group || &wave.join != destination || wave.branches.is_empty() { return Err(invalid()); }
            let current = session::load(tx, parent)?;
            if current.workflow_id != *workflow { return Err(invalid()); }
            let mut branches = Vec::with_capacity(wave.branches.len());
            for (index, branch) in wave.branches.iter().enumerate() {
                if branch.index != index { return Err(invalid()); }
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.reservation != branch.reservation || entry.is_fenced() || entry.phase != NestedInvocationPhase::ChildTerminal { return Err(invalid()); }
                let data = journal::hydrate(tx, &branch.reservation.key, "terminal")?;
                if entry.terminal_receipt_digest.as_deref() != Some(sha256_hex(&data).as_str()) { return Err(invalid()); }
                let receipt: LocalFanoutReceipt = serde_json::from_slice(&data).map_err(backend)?;
                if receipt.status != LocalFanoutStatus::Completed || receipt.output.is_none() { return Err(invalid()); }
                branches.push(json!({"index":index,"status":receipt.status,"item":branch.item,"output":receipt.output}));
            }
            let join = json!({"groupId":group,"allBranchesCompleted":true,"branches":branches,"context":wave.context});
            let identity = serde_json::to_vec(&(parent.as_str(), source.as_str(), group)).map_err(backend)?;
            let message_id = format!("fanout-join-{}", sha256_hex(&identity));
            if !current.messages.iter().any(|message| message.communication_id.as_str() == message_id && message.source_step_execution_id == *source && &message.to_step_id == destination && message.lifecycle_status == MessageLifecycleStatus::Delivered && message.delivery_kind == MessageDeliveryKind::Direct && message.payload == json!({"fanoutJoin":join})) { return Err(invalid()); }
            Ok(Some(join))
        })
    }
}
