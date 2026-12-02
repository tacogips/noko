//! Atomic publication of fully successful claimed local waves.
use crate::{SqliteStore, journal, local_fanout, session};
use noko_memory::digest::sha256_hex;
use noko_session::{
    CommunicationId, ExecutionStatus, FailureKind, LocalFanoutReceipt, LocalFanoutStatus,
    LocalFanoutWave, MessageDeliveryKind, MessageLifecycleStatus, NestedInvocationPhase,
    SessionSnapshot, SessionStatus, StoreError, WorkflowMessage,
};
use rusqlite::params;
use serde_json::json;

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}
fn backend(error: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(error.to_string())
}

/// Build the canonical join entry shared by publication and replay validation.
pub(crate) fn join_item(
    branch: &noko_session::LocalFanoutBranch,
    receipt: &LocalFanoutReceipt,
    dispatch: Option<&noko_session::LocalFanoutDispatch>,
) -> serde_json::Value {
    let mut item = json!({"index": branch.index, "status": receipt.status, "item": branch.item});
    match receipt.status {
        LocalFanoutStatus::Completed => item["output"] = json!(receipt.output),
        LocalFanoutStatus::Skipped => item["blockedBy"] = json!(receipt.blocked_by),
        LocalFanoutStatus::Failed | LocalFanoutStatus::Cancelled => {
            item["failureKind"] = json!(receipt.failure_kind)
        }
    }
    if let Some(dispatch) = dispatch {
        item["branchId"] = json!(dispatch.branch_id);
    }
    item
}

/// Build the complete durable delivery payload for publication and replay.
pub(crate) fn join_envelope(
    wave: &LocalFanoutWave,
    mut branches: Vec<serde_json::Value>,
    failed_branches: Vec<serde_json::Value>,
    failed: bool,
    partial: bool,
) -> serde_json::Value {
    let join = if failed {
        branches.extend(failed_branches.iter().cloned());
        branches.sort_by_key(|branch| branch["index"].as_u64().unwrap_or(u64::MAX));
        let mut join = json!({"groupId": wave.group, "allBranchesCompleted": false, "branches": branches, "context": wave.context});
        if wave.branches.iter().any(|branch| {
            branch
                .reservation
                .metadata
                .get("callee")
                .is_some_and(|callee| !callee.is_null())
        }) {
            join["failedBranches"] = json!(failed_branches);
        }
        join
    } else {
        let mut join = json!({"groupId": wave.group, "allBranchesCompleted": failed_branches.is_empty(), "branches": branches, "context": wave.context});
        if partial {
            join["failedBranches"] = json!(failed_branches);
        }
        join
    };
    json!({"fanoutJoin": join})
}

impl SqliteStore {
    pub(crate) fn publish_local(
        &self,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        wave: &LocalFanoutWave,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        self.immediate_transaction(|tx| {
            local_fanout::guard(tx, expected, wave, owner, generation)?;
            local_fanout::pinned(tx, expected, wave)?;
            let failed = next.status == SessionStatus::Failed && next.failure_kind == Some(FailureKind::FanoutDispatchFailed);
            if failed {
                if next.current_step_id != expected.current_step_id { return Err(invalid()); }
            } else if wave.branches.is_empty() || next.current_step_id.as_ref() != Some(&wave.join) || expected.current_step_id == next.current_step_id { return Err(invalid()); }
            let positions: Vec<_> = expected.executions.iter().enumerate().filter(|(_, e)| e.execution_id == wave.execution).map(|(i, _)| i).collect();
            if positions.len() != 1 || next.executions.len() != expected.executions.len() { return Err(invalid()); }
            let index = positions[0];
            let previous = &expected.executions[index];
            let result = &next.executions[index];
            if previous.status != ExecutionStatus::Running || previous.accepted_output.is_none() || previous.pending_route_publication().is_none() || expected.current_step_id.as_ref() != Some(&previous.step_id) || (if failed { result.status != ExecutionStatus::Failed || result.failure_kind != Some(FailureKind::FanoutDispatchFailed) } else { result.status != ExecutionStatus::Completed }) || result.completed_at.is_none() || result.execution_id != previous.execution_id { return Err(invalid()); }
            let mut expected_metadata = previous.metadata.clone();
            let mut actual_metadata = result.metadata.clone();
            let expected_object = expected_metadata.as_object_mut().ok_or_else(invalid)?;
            expected_object.remove("pendingRoutePublication");
            expected_object.remove("selectedTransitionLabel");
            let actual_object = actual_metadata.as_object_mut().ok_or_else(invalid)?;
            if actual_object.remove("pendingRoutePublication").is_some() { return Err(invalid()); }
            actual_object.remove("selectedTransitionLabel");
            if expected_metadata != actual_metadata { return Err(invalid()); }
            let mut normalized = next.clone();
            normalized.current_step_id = expected.current_step_id.clone();
            normalized.status = expected.status;
            normalized.failure_kind = expected.failure_kind.clone();
            normalized.updated_at = expected.updated_at;
            let mut source = result.clone();
            source.status = previous.status;
            source.failure_kind = previous.failure_kind.clone();
            source.failure_reason = previous.failure_reason.clone();
            source.completed_at = previous.completed_at;
            source.metadata = previous.metadata.clone();
            normalized.executions[index] = source;
            if normalized != *expected { return Err(invalid()); }
            let cancelled: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND (pending=1 OR pending_handover=1))", params![expected.session_id.as_str()], |row| row.get(0)).map_err(backend)?;
            if cancelled { return Err(StoreError::CancellationPending); }
            let proven: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs p JOIN workflow_session_claims c ON c.session_id=p.session_id AND c.owner=p.owner AND c.execution_id=p.attempt_id WHERE p.session_id=?1 AND p.owner=?2 AND p.attempt_id=?4 AND p.settled=1 AND c.generation=?3 AND c.phase='active')", params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()], |row| row.get(0)).map_err(backend)?;
            if !proven { return Err(invalid()); }
            let callee = local_fanout::wave_callee(wave)?;
            let mut branches = Vec::with_capacity(wave.branches.len());
            let mut failed_branches = Vec::new();
            for branch in &wave.branches {
                let entry = journal::load(tx, &branch.reservation.key)?.ok_or_else(invalid)?;
                if entry.reservation != branch.reservation || entry.is_fenced() || entry.phase != NestedInvocationPhase::ChildTerminal { return Err(invalid()); }
                let data = journal::hydrate(tx, &branch.reservation.key, "terminal")?;
                if entry.terminal_receipt_digest.as_deref() != Some(sha256_hex(&data).as_str()) { return Err(invalid()); }
                let receipt: LocalFanoutReceipt = serde_json::from_slice(&data).map_err(backend)?;

                let dispatch = if branch.reservation.metadata.get("dispatchVersion").is_some() { Some(crate::local_fanout_deps::dispatch(branch)?) } else { None };
                if receipt.status == LocalFanoutStatus::Skipped {
                    if dispatch.is_none() || receipt.output.is_some() || receipt.failure_kind.is_some() || receipt.blocked_by.is_empty() || !crate::local_fanout_deps::child_absent(tx, &branch.reservation.key, &branch.reservation.child_session_id)? { return Err(invalid()); }
                    failed_branches.push(join_item(branch, &receipt, dispatch.as_ref()));
                    continue;
                }
                let child = session::load(tx, &branch.reservation.child_session_id)?;
                if child.parent_session_id.as_ref() != Some(&expected.session_id)
                    || child.root_session_id != expected.root_session_id
                    || child.workflow_id != *callee.as_ref().map_or(&expected.workflow_id, |pin| &pin.workflow_id) { return Err(invalid()); }
                if receipt.status == LocalFanoutStatus::Completed {
                    let terminal = child.executions.last().ok_or_else(invalid)?;
                    let output = if callee.is_none() && terminal.completes_root_without_output() == Some(true) {
                        child.messages.iter().rev().find(|message| Some(&message.to_step_id) == child.current_step_id.as_ref()).map(|message| &message.payload).or(terminal.accepted_output.as_ref())
                    } else { terminal.accepted_output.as_ref() };
                    if child.status != SessionStatus::Completed || (callee.is_none() && (child.current_step_id.as_ref() != Some(&wave.join)
                        || terminal.completes_root_without_output() != Some(true))) || terminal.status != ExecutionStatus::Completed
                        || receipt.output.as_ref() != output || output.is_none() || receipt.failure_kind.is_some()
                        || journal::list_by_parent(tx, &child.session_id)?.iter().any(|entry| entry.phase != NestedInvocationPhase::Delivered || entry.is_fenced()) { return Err(invalid()); }
                    branches.push(join_item(branch, &receipt, dispatch.as_ref()));
                } else {
                    let valid = match receipt.status {
                        LocalFanoutStatus::Failed => child.status == SessionStatus::Failed && child.failure_kind.is_some() && child.failure_kind != Some(FailureKind::MaxStepsExceeded) && child.failure_kind == receipt.failure_kind,
                        LocalFanoutStatus::Cancelled => child.status == SessionStatus::Cancelled && child.failure_kind == receipt.failure_kind,
                        LocalFanoutStatus::Completed | LocalFanoutStatus::Skipped => false,
                    };
                    if !valid || receipt.output.is_some() { return Err(invalid()); }
                    failed_branches.push(join_item(branch, &receipt, dispatch.as_ref()));
                }
            }
            let partial = wave.failure_policy == Some(noko_workflow::fanout::FanoutFailurePolicy::CollectPartial);
            let should_fail = if partial { branches.is_empty() } else { !failed_branches.is_empty() };
            if failed != should_fail { return Err(invalid()); }
            if failed {
                let identity = serde_json::to_vec(&(expected.session_id.as_str(), wave.execution.as_str(), &wave.group)).map_err(backend)?;
                let message_id = CommunicationId::new(format!("fanout-join-{}", sha256_hex(&identity))).map_err(backend)?;
                if next.messages.iter().any(|message| message.communication_id == message_id) { return Err(invalid()); }
                let created_order = next.messages.iter().map(|message| message.created_order).max().unwrap_or(0).checked_add(1).ok_or_else(invalid)?;
                let mut failed_next = next.clone();
                failed_next.messages.push(WorkflowMessage {
                    communication_id: message_id,
                    from_step_id: previous.step_id.clone(),
                    to_step_id: wave.join.clone(),
                    source_step_execution_id: previous.execution_id.clone(),
                    lifecycle_status: MessageLifecycleStatus::Delivered,
                    delivery_kind: MessageDeliveryKind::Direct,
                    payload: join_envelope(wave, branches, failed_branches, failed, partial),
                    created_order,
                    created_at: next.updated_at,
                });
                session::save_claimed_authorized(tx, &failed_next, false, None)?;
                let changed = tx.connection().execute("UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4", params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()]).map_err(backend)?;
                if changed != 1 { return Err(invalid()); }
                return Ok(());
            }
            let identity = serde_json::to_vec(&(expected.session_id.as_str(), wave.execution.as_str(), &wave.group)).map_err(backend)?;
            let message_id = CommunicationId::new(format!("fanout-join-{}", sha256_hex(&identity))).map_err(backend)?;
            if next.messages.iter().any(|message| message.communication_id == message_id) { return Err(invalid()); }
            let created_order = next.messages.iter().map(|message| message.created_order).max().unwrap_or(0).checked_add(1).ok_or_else(invalid)?;
            let mut delivered = next.clone();
            delivered.messages.push(WorkflowMessage {
                    communication_id: message_id,
                    from_step_id: previous.step_id.clone(),
                    to_step_id: wave.join.clone(),
                    source_step_execution_id: previous.execution_id.clone(),
                    lifecycle_status: MessageLifecycleStatus::Delivered,
                    delivery_kind: MessageDeliveryKind::Direct,
                    payload: join_envelope(wave, branches, failed_branches, failed, partial),
                    created_order,
                    created_at: next.updated_at,
                });
            session::save_claimed_authorized(tx, &delivered, false, None)?;
            let changed = tx.connection().execute("UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4", params![expected.session_id.as_str(), owner, generation, wave.execution.as_str()]).map_err(backend)?;
            if changed != 1 { return Err(invalid()); }
            Ok(())
        })
    }
}
