//! Durable, runner-owned fanout join publication.
use crate::error::backend;
use crate::{SqliteStore, Tx, attempt_proof, journal, session};
use noko_memory::digest::{canonical_json, sha256_hex};
use noko_session::{
    CommunicationId, ExecutionId, ExecutionStatus, FailureKind, InvocationKey, MessageDeliveryKind,
    MessageLifecycleStatus, NestedInvocationKind, NestedInvocationPhase, SessionId,
    SessionSnapshot, SessionStatus, StoreError, WorkflowMessage,
};
use noko_sqlitex::turso::{OptionalExtension, params};
use noko_workflow::model::{StepId, WorkflowId};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

const MAX_BYTES: usize = 16_000_000;
const MAX_BRANCHES: usize = 10_000;

/// Exact trusted identity of one fanout wave.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FanoutJoinKey {
    pub workflow_id: WorkflowId,
    pub parent_session_id: SessionId,
    pub source_execution_id: ExecutionId,
    pub group_id: String,
}
/// An ordered branch and its immutable input batch.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FanoutJoinBranch {
    pub invocation_key: InvocationKey,
    pub item: Value,
}
/// Pinned wave supplied by the trusted runner, with its Array Batch receipt.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FanoutJoinWave {
    pub key: FanoutJoinKey,
    pub branches: Vec<FanoutJoinBranch>,
    pub context: Value,
    /// Authored destination resolved by the runner; legacy waves omit this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub join_step_id: Option<StepId>,
    /// Whether the authored wave uses a shared workspace.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub shared_workspace: bool,
}
/// Terminal journal payload format used by this publication contract.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FanoutTerminalReceipt {
    pub status: FanoutTerminalStatus,
    pub output: Option<Value>,
}
/// Supported terminal branch states.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FanoutTerminalStatus {
    Completed,
    Failed,
}

fn invalid() -> StoreError {
    StoreError::InvocationConflict
}
fn checked(v: &Value, depth: usize) -> Result<(), StoreError> {
    if depth > 64 {
        return Err(invalid());
    }
    match v {
        Value::Number(n) if n.as_i64().is_none() => return Err(invalid()),
        Value::Array(a) => {
            for v in a {
                checked(v, depth + 1)?;
            }
        }
        Value::Object(m) => {
            for v in m.values() {
                checked(v, depth + 1)?;
            }
        }
        _ => (),
    }
    Ok(())
}
fn bytes(v: &Value) -> Result<Vec<u8>, StoreError> {
    checked(v, 0)?;
    let b = canonical_json(v).map_err(backend)?;
    if b.len() > MAX_BYTES {
        return Err(invalid());
    }
    Ok(b)
}
fn scope(key: &FanoutJoinKey) -> Result<[&str; 4], StoreError> {
    if key.group_id.is_empty() || key.group_id.len() > 1024 {
        return Err(invalid());
    }
    Ok([
        key.workflow_id.as_str(),
        key.parent_session_id.as_str(),
        key.source_execution_id.as_str(),
        &key.group_id,
    ])
}
fn validate_wave(w: &FanoutJoinWave) -> Result<(), StoreError> {
    scope(&w.key)?;
    if w.branches.len() > MAX_BRANCHES {
        return Err(invalid());
    }
    let c = w.context.as_object().ok_or_else(invalid)?;
    if c.len() != 4 || c.get("version") != Some(&json!(1)) {
        return Err(invalid());
    }
    let identity = c
        .get("identityKey")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 256)
        .ok_or_else(invalid)?;
    if !c.contains_key("context") {
        return Err(invalid());
    }
    let digests = c
        .get("batchDigests")
        .and_then(Value::as_array)
        .filter(|a| a.len() == w.branches.len())
        .ok_or_else(invalid)?;
    let mut keys = HashSet::new();
    let mut ids = HashSet::new();
    let mut count = 0usize;
    for (branch, digest) in w.branches.iter().zip(digests) {
        if !keys.insert(&branch.invocation_key)
            || digest.as_str() != Some(sha256_hex(&bytes(&branch.item)?).as_str())
        {
            return Err(invalid());
        }
        let items = branch
            .item
            .as_array()
            .filter(|a| !a.is_empty())
            .ok_or_else(invalid)?;
        count = count.checked_add(items.len()).ok_or_else(invalid)?;
        if count > MAX_BRANCHES {
            return Err(invalid());
        }
        for item in items {
            let id = item
                .get(identity)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or_else(invalid)?;
            if !ids.insert(id) {
                return Err(invalid());
            }
        }
    }
    bytes(&serde_json::to_value(w).map_err(backend)?)?;
    Ok(())
}
fn check_scope(tx: &Tx<'_>, key: &FanoutJoinKey) -> Result<SessionSnapshot, StoreError> {
    let parent = session::load(tx, &key.parent_session_id)?;
    if parent.workflow_id != key.workflow_id
        || !parent.executions.iter().any(|e| {
            e.execution_id == key.source_execution_id && e.status == ExecutionStatus::Completed
        })
    {
        return Err(invalid());
    }
    Ok(parent)
}
fn query(tx: &Tx<'_>, key: &FanoutJoinKey) -> Result<Option<(String, Option<String>)>, StoreError> {
    let p = scope(key)?;
    tx.connection().query_row("SELECT wave_json, join_json FROM workflow_fanout_joins WHERE workflow_id=?1 AND parent_session_id=?2 AND source_execution_id=?3 AND group_id=?4", params![p[0],p[1],p[2],p[3]], |r| Ok((r.get(0)?,r.get(1)?))).optional().map_err(backend)
}
impl SqliteStore {
    /// Pin the complete wave before dispatch; divergent replays fail closed.
    pub fn prepare_fanout_join(&self, wave: &FanoutJoinWave) -> Result<(), StoreError> {
        validate_wave(wave)?;
        self.immediate_transaction(|tx| {
            check_scope(tx, &wave.key)?;
            let json = String::from_utf8(bytes(&serde_json::to_value(wave).map_err(backend)?)?)
                .map_err(backend)?;
            if let Some((old, _)) = query(tx, &wave.key)? {
                return if old == json { Ok(()) } else { Err(invalid()) };
            }
            let p = scope(&wave.key)?;
            tx.connection()
                .execute(
                    "INSERT INTO workflow_fanout_joins VALUES (?1,?2,?3,?4,?5,NULL)",
                    params![p[0], p[1], p[2], p[3], json],
                )
                .map_err(backend)?;
            Ok(())
        })
    }
    /// Pin a wave against the exact running parent and active claim before dispatch.
    pub fn prepare_claimed_fanout_join(
        &self,
        wave: &FanoutJoinWave,
        expected: &SessionSnapshot,
        owner: &str,
        generation: &str,
    ) -> Result<(), StoreError> {
        validate_wave(wave)?;
        if wave.join_step_id.is_none() {
            return Err(invalid());
        }
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            if expected.session_id != wave.key.parent_session_id
                || expected.workflow_id != wave.key.workflow_id
                || !expected.executions.iter().any(|e| e.execution_id == wave.key.source_execution_id && e.status == ExecutionStatus::Running)
            {
                return Err(invalid());
            }
            let active: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_session_claims WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4)",
                params![expected.session_id.as_str(), owner, generation, wave.key.source_execution_id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !active { return Err(invalid()); }
            let json = String::from_utf8(bytes(&serde_json::to_value(wave).map_err(backend)?)?).map_err(backend)?;
            if let Some((old, _)) = query(tx, &wave.key)? {
                return if old == json { Ok(()) } else { Err(invalid()) };
            }
            let p = scope(&wave.key)?;
            tx.connection().execute("INSERT INTO workflow_fanout_joins VALUES (?1,?2,?3,?4,?5,NULL)", params![p[0],p[1],p[2],p[3],json]).map_err(backend)?;
            Ok(())
        })
    }

    /// Settle the source, publish its canonical join and advance its claimed parent atomically.
    /// The caller supplies the exact durable parent and its completed successor.
    pub fn settle_claimed_fanout_join(
        &self,
        key: &FanoutJoinKey,
        expected: &SessionSnapshot,
        next: &SessionSnapshot,
        owner: &str,
        generation: &str,
    ) -> Result<Value, StoreError> {
        self.immediate_transaction(|tx| {
            attempt_proof::check_claim(tx, expected, owner, generation)?;
            if expected.session_id != key.parent_session_id || expected.workflow_id != key.workflow_id
                || next.session_id != expected.session_id || next.workflow_id != expected.workflow_id
                || expected.current_step_id == next.current_step_id
            { return Err(invalid()); }
            let cancelled: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND (pending=1 OR pending_handover=1))",
                params![expected.session_id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if cancelled { return Err(StoreError::CancellationPending); }
            let (wave_json, _) = query(tx, key)?.ok_or(StoreError::NotFound)?;
            let wave: FanoutJoinWave = serde_json::from_str(&wave_json).map_err(backend)?;
            validate_wave(&wave)?;
            if wave.key != *key || wave.join_step_id.is_none() || next.current_step_id != wave.join_step_id { return Err(invalid()); }
            let positions: Vec<_> = expected.executions.iter().enumerate().filter(|(_, e)| e.execution_id == key.source_execution_id).map(|(i, _)| i).collect();
            if positions.len() != 1 || next.executions.len() != expected.executions.len() { return Err(invalid()); }
            let index = positions[0];
            let previous = &expected.executions[index];
            let result = &next.executions[index];
            if previous.status != ExecutionStatus::Running || previous.accepted_output.is_none()
                || previous.pending_route_publication().is_none()
                || expected.current_step_id.as_ref() != Some(&previous.step_id)
                || result.status != ExecutionStatus::Completed || result.completed_at.is_none()
                || result.execution_id != previous.execution_id
            { return Err(invalid()); }
            let mut expected_metadata = previous.metadata.clone();
            let mut actual_metadata = result.metadata.clone();
            let expected_object = expected_metadata.as_object_mut().ok_or_else(invalid)?;
            expected_object.remove("pendingRoutePublication");
            expected_object.remove("selectedTransitionLabel");
            let actual_object = actual_metadata.as_object_mut().ok_or_else(invalid)?;
            if actual_object.remove("pendingRoutePublication").is_some() { return Err(invalid()); }
            actual_object.remove("selectedTransitionLabel");
            if expected_metadata != actual_metadata { return Err(invalid()); }
            // Only the source completion fields, its publication metadata, cursor and timestamp may change.
            let mut normalized = next.clone();
            normalized.current_step_id = expected.current_step_id.clone();
            normalized.updated_at = expected.updated_at;
            let mut source = result.clone();
            source.status = previous.status;
            source.completed_at = previous.completed_at;
            source.metadata = previous.metadata.clone();
            normalized.executions[index] = source;
            if normalized != *expected { return Err(invalid()); }
            let proven: bool = tx.connection().query_row(
                "SELECT EXISTS(SELECT 1 FROM workflow_attempt_proofs p JOIN workflow_session_claims c ON c.session_id=p.session_id AND c.owner=p.owner AND c.execution_id=p.attempt_id WHERE p.session_id=?1 AND p.owner=?2 AND p.attempt_id=?4 AND p.settled=1 AND c.generation=?3 AND c.phase='active')",
                params![expected.session_id.as_str(), owner, generation, key.source_execution_id.as_str()], |row| row.get::<_, i64>(0).map(|v| v != 0),
            ).map_err(backend)?;
            if !proven { return Err(invalid()); }
            session::save_claimed_authorized_with_stored(tx, next, Some(expected), false, None)?;
            let join = publish(tx, key)?;
            let mut delivered = next.clone();
            let destination = wave.join_step_id.as_ref().ok_or_else(invalid)?;
            let message_id = CommunicationId::new(format!("fanout-join-{}", sha256_hex(&bytes(&serde_json::to_value(key).map_err(backend)?)?))).map_err(backend)?;
            if delivered.messages.iter().any(|message| message.communication_id == message_id) { return Err(invalid()); }
            let created_order = delivered.messages.iter().map(|message| message.created_order).max().unwrap_or(0).checked_add(1).ok_or_else(invalid)?;
            delivered.messages.push(WorkflowMessage {
                communication_id: message_id,
                from_step_id: previous.step_id.clone(),
                to_step_id: destination.clone(),
                source_step_execution_id: previous.execution_id.clone(),
                lifecycle_status: MessageLifecycleStatus::Delivered,
                delivery_kind: MessageDeliveryKind::Direct,
                payload: json!({"fanoutJoin": join}),
                created_order,
                created_at: next.updated_at,
                transition_condition: result
                    .metadata
                    .get("selectedTransitionLabel")
                    .and_then(Value::as_str)
                    .map(str::to_owned),
            });
            session::save_claimed_authorized(tx, &delivered, false, None)?;
            let changed = tx.connection().execute(
                "UPDATE workflow_session_claims SET phase='reserved', execution_id=NULL WHERE session_id=?1 AND owner=?2 AND generation=?3 AND phase='active' AND execution_id=?4",
                params![expected.session_id.as_str(), owner, generation, key.source_execution_id.as_str()],
            ).map_err(backend)?;
            if changed != 1 { return Err(invalid()); }
            Ok(join)
        })
    }

    /// Publish a canonical join after all pinned branch receipts are durably terminal.
    pub fn publish_fanout_join(&self, key: &FanoutJoinKey) -> Result<Value, StoreError> {
        self.immediate_transaction(|tx| publish(tx, key))
    }
    /// Read only the exact runner-owned identity supplied by trusted host context.
    pub fn read_fanout_join(&self, key: &FanoutJoinKey) -> Result<Option<Value>, StoreError> {
        self.transaction(|tx| {
            let Some((_, Some(join))) = query(tx, key)? else {
                return Ok(None);
            };
            let value: Value = serde_json::from_str(&join).map_err(backend)?;
            if bytes(&value)? != join.as_bytes() {
                return Err(invalid());
            }
            Ok(Some(value))
        })
    }
}
fn publish(tx: &Tx<'_>, key: &FanoutJoinKey) -> Result<Value, StoreError> {
    let parent = check_scope(tx, key)?;
    let (wave_json, old) = query(tx, key)?.ok_or(StoreError::NotFound)?;
    let wave: FanoutJoinWave = serde_json::from_str(&wave_json).map_err(backend)?;
    validate_wave(&wave)?;
    if wave.key != *key {
        return Err(invalid());
    }
    let entries = journal::list_by_parent(tx, &key.parent_session_id)?;
    if entries.iter().any(|e| {
        e.reservation.source_step_execution_id == key.source_execution_id
            && e.reservation.kind == NestedInvocationKind::Fanout
            && e.reservation
                .metadata
                .get("groupId")
                .and_then(Value::as_str)
                .is_none()
    }) {
        return Err(invalid());
    }
    let matching: Vec<_> = entries
        .iter()
        .filter(|e| {
            e.reservation.source_step_execution_id == key.source_execution_id
                && e.reservation.kind == NestedInvocationKind::Fanout
                && e.reservation
                    .metadata
                    .get("groupId")
                    .and_then(Value::as_str)
                    == Some(key.group_id.as_str())
        })
        .collect();
    if matching.len() != wave.branches.len() {
        return Err(invalid());
    }
    let mut by_key = HashMap::with_capacity(matching.len());
    for entry in &matching {
        by_key.entry(&entry.reservation.key).or_insert(*entry);
    }
    let mut branches = Vec::new();
    let mut complete = true;
    for (index, b) in wave.branches.iter().enumerate() {
        let e = by_key.get(&b.invocation_key).ok_or_else(invalid)?;
        if e.is_fenced()
            || !matches!(
                e.phase,
                NestedInvocationPhase::ChildTerminal | NestedInvocationPhase::Delivered
            )
        {
            return Err(invalid());
        }
        let child = session::load(tx, &e.reservation.child_session_id)?;
        if child.parent_session_id.as_ref() != Some(&key.parent_session_id)
            || child.root_session_id != parent.root_session_id
            || child.workflow_id != key.workflow_id
        {
            return Err(invalid());
        }
        let receipt_bytes = journal::hydrate(tx, &b.invocation_key, "terminal")?;
        if e.terminal_receipt_digest.as_deref() != Some(sha256_hex(&receipt_bytes).as_str()) {
            return Err(invalid());
        }
        let receipt: FanoutTerminalReceipt =
            serde_json::from_slice(&receipt_bytes).map_err(backend)?;
        match receipt.status {
            FanoutTerminalStatus::Completed if child.status == SessionStatus::Completed => {
                if journal::list_by_parent(tx, &child.session_id)?
                    .iter()
                    .any(|i| i.phase != NestedInvocationPhase::Delivered || i.is_fenced())
                {
                    return Err(invalid());
                }
                let terminal = child.executions.last().ok_or_else(invalid)?;
                let output = if terminal.completes_root_without_output() == Some(true) {
                    child
                        .messages
                        .iter()
                        .rev()
                        .find(|m| Some(&m.to_step_id) == child.current_step_id.as_ref())
                        .map(|m| &m.payload)
                        .or(terminal.accepted_output.as_ref())
                } else {
                    terminal.accepted_output.as_ref()
                };
                if terminal.status != ExecutionStatus::Completed
                    || output.is_none()
                    || receipt.output.as_ref() != output
                {
                    return Err(invalid());
                }
            }
            FanoutTerminalStatus::Failed
                if child.status == SessionStatus::Cancelled
                    || (child.status == SessionStatus::Failed
                        && child.failure_kind.is_some()
                        && child.failure_kind != Some(FailureKind::MaxStepsExceeded)) =>
            {
                if receipt.output.is_some() {
                    return Err(invalid());
                }
                for inner in journal::list_by_parent(tx, &child.session_id)? {
                    if inner.phase == NestedInvocationPhase::Delivered && !inner.is_fenced() {
                        continue;
                    }
                    if !inner.is_fenced() {
                        return Err(invalid());
                    }
                    match session::load(tx, &inner.reservation.child_session_id) {
                        Ok(snapshot) if snapshot.status != SessionStatus::Running => (),
                        Err(StoreError::NotFound) => (),
                        _ => return Err(invalid()),
                    }
                }
                complete = false;
            }
            _ => return Err(invalid()),
        }
        branches.push(
            json!({"index":index,"status":receipt.status,"item":b.item,"output":receipt.output}),
        );
    }
    let mut join = json!({"groupId":key.group_id,"allBranchesCompleted":complete,"branches":branches,"context":wave.context});
    if wave.shared_workspace {
        join["writeOwnership"] = json!({"mode": "shared-workspace", "isolated": false});
    }
    let canonical = String::from_utf8(bytes(&join)?).map_err(backend)?;
    if let Some(old) = old {
        return if old == canonical {
            Ok(join)
        } else {
            Err(invalid())
        };
    }
    let p = scope(key)?;
    tx.connection().execute("UPDATE workflow_fanout_joins SET join_json=?5 WHERE workflow_id=?1 AND parent_session_id=?2 AND source_execution_id=?3 AND group_id=?4", params![p[0],p[1],p[2],p[3],canonical]).map_err(backend)?;
    Ok(join)
}
