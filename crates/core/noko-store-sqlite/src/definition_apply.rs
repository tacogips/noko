//! Durable intent and write-once settlement for workflow definition application.
//!
//! A committed settlement is an assertion by the caller, which must first verify the
//! exact registry operation receipt. Matching registry bytes or revision are not proof.
use crate::{SqliteStore, Tx, session};
use noko_session::{ExecutionId, ExecutionStatus, SessionId, SessionStatus, StoreError};
use noko_workflow::model::StepId;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

pub(crate) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS workflow_definition_apply_receipts (
 session_id TEXT PRIMARY KEY REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE,
 binding_json TEXT NOT NULL,
 result_json TEXT
);
CREATE TABLE IF NOT EXISTS workflow_definition_apply_fences (
 session_id TEXT PRIMARY KEY REFERENCES workflow_definition_apply_receipts(session_id) ON DELETE CASCADE,
 transaction_id TEXT NOT NULL CHECK(length(transaction_id) > 0)
);
CREATE TRIGGER IF NOT EXISTS workflow_definition_apply_fence_update BEFORE UPDATE ON workflow_definition_apply_fences
BEGIN SELECT RAISE(ABORT, 'immutable apply fence'); END;
CREATE TRIGGER IF NOT EXISTS workflow_definition_apply_fence_delete BEFORE DELETE ON workflow_definition_apply_fences
WHEN EXISTS(SELECT 1 FROM workflow_definition_apply_receipts WHERE session_id=OLD.session_id)
BEGIN SELECT RAISE(ABORT, 'immutable apply fence'); END;
CREATE TRIGGER IF NOT EXISTS workflow_definition_apply_snapshot_guard BEFORE DELETE ON workflow_runtime_snapshots
WHEN EXISTS(SELECT 1 FROM workflow_definition_apply_receipts r JOIN workflow_definition_apply_fences f ON f.session_id=r.session_id WHERE r.session_id=OLD.session_id AND r.result_json IS NULL)
BEGIN SELECT RAISE(ABORT, 'unsettled fenced apply'); END;
CREATE TRIGGER IF NOT EXISTS workflow_definition_apply_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN
 DELETE FROM workflow_definition_apply_receipts WHERE session_id=OLD.session_id;
END;
CREATE TRIGGER IF NOT EXISTS workflow_definition_apply_immutable BEFORE UPDATE ON workflow_definition_apply_receipts
WHEN NEW.session_id != OLD.session_id OR NEW.binding_json != OLD.binding_json OR OLD.result_json IS NOT NULL OR NEW.result_json IS NULL
BEGIN SELECT RAISE(ABORT, 'immutable apply receipt'); END;
";

/// Exact host-authenticated operation and immutable admission pin.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DefinitionApplyIntent {
    pub owner: String,
    pub session_id: SessionId,
    pub execution_id: ExecutionId,
    pub step_id: StepId,
    pub operation_id: String,
    pub origin_id: String,
    pub base_revision: String,
    pub registry_digest: String,
    pub new_revision: String,
    pub context_sha256: String,
    pub proposal_sha256: String,
    pub request_sha256: String,
}

/// Terminal result. Committed requires an exact registry operation receipt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub enum DefinitionApplySettlement {
    Committed { new_revision: String },
    Rejected { reason: String },
}

/// Persisted binding and its optional terminal result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DefinitionApplyRecord {
    pub intent: DefinitionApplyIntent,
    pub settlement: Option<DefinitionApplySettlement>,
    /// Registry transaction bound at the publication fence, if present.
    pub fence: Option<String>,
}

fn backend(e: impl std::fmt::Display) -> StoreError {
    StoreError::Backend(e.to_string())
}
fn conflict() -> StoreError {
    StoreError::InvocationConflict
}
fn valid_digest(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn operation_id(session: &str, execution: &str) -> String {
    let mut ctx = ring::digest::Context::new(&ring::digest::SHA256);
    for part in [session, execution] {
        ctx.update(&(part.len() as u64).to_be_bytes());
        ctx.update(part.as_bytes());
    }
    ctx.finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn validate_binding(i: &DefinitionApplyIntent) -> Result<(), StoreError> {
    if i.owner.is_empty()
        || i.origin_id.is_empty()
        || i.base_revision.is_empty()
        || i.registry_digest.is_empty()
        || i.new_revision.is_empty()
        || [&i.context_sha256, &i.proposal_sha256, &i.request_sha256]
            .iter()
            .any(|s| !valid_digest(s))
        || i.operation_id != operation_id(i.session_id.as_str(), i.execution_id.as_str())
    {
        return Err(conflict());
    }
    Ok(())
}
fn read(tx: &Tx<'_>, id: &SessionId) -> Result<Option<DefinitionApplyRecord>, StoreError> {
    let row: Option<(String, Option<String>, Option<String>)> = tx.connection().query_row(
        "SELECT r.binding_json,r.result_json,f.transaction_id FROM workflow_definition_apply_receipts r LEFT JOIN workflow_definition_apply_fences f ON f.session_id=r.session_id WHERE r.session_id=?1", [id.as_str()], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))
    ).optional().map_err(backend)?;
    row.map(|(binding, result, fence)| {
        Ok(DefinitionApplyRecord {
            intent: serde_json::from_str(&binding).map_err(backend)?,
            fence,
            settlement: result
                .map(|s| serde_json::from_str(&s).map_err(backend))
                .transpose()?,
        })
    })
    .transpose()
}
fn authenticate(tx: &Tx<'_>, intent: &DefinitionApplyIntent) -> Result<(), StoreError> {
    let (_, snapshot) =
        session::load_owned(tx, &intent.session_id, &intent.owner)?.ok_or_else(conflict)?;
    let current = snapshot.executions.last().ok_or_else(conflict)?;
    if snapshot.session_id != snapshot.root_session_id
        || snapshot.parent_session_id.is_some()
        || snapshot.recovery_lineage.is_some()
        || snapshot.status != SessionStatus::Running
        || snapshot.current_step_id.as_ref() != Some(&intent.step_id)
        || current.execution_id != intent.execution_id
        || current.step_id != intent.step_id
        || current.status != ExecutionStatus::Running
        || current.attempt != 1
    {
        return Err(conflict());
    }
    let cancelled: bool = tx.connection().query_row("SELECT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?1 AND (pending != 0 OR pending_handover != 0))", [intent.session_id.as_str()], |r| r.get(0)).map_err(backend)?;
    let admission = session::admission::read(tx, &intent.session_id)?.ok_or_else(conflict)?;
    let source = serde_json::json!({"originId":intent.origin_id,"mutableRegistryDigest":intent.registry_digest,"definitionRevision":intent.base_revision});
    if cancelled
        || admission.get("version").and_then(serde_json::Value::as_u64) != Some(3)
        || admission.get("workflowSource") != Some(&source)
    {
        return Err(conflict());
    }
    crate::workflows::history_bridge::enforce_catalog_write_guard(tx, &intent.origin_id)
        .map_err(|_| conflict())?;
    Ok(())
}
impl SqliteStore {
    /// Begin an intent atomically against the current owned root execution and admission.
    /// Exact replay returns the original record; any different binding conflicts.
    pub fn begin_definition_apply(
        &self,
        intent: &DefinitionApplyIntent,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        validate_binding(intent)?;
        self.immediate_transaction(|tx| {
            authenticate(tx, intent)?;
            if let Some(record) = read(tx, &intent.session_id)? {
                if record.intent != *intent { return Err(conflict()); }
                return Ok(record);
            }
            let binding = serde_json::to_string(intent).map_err(backend)?;
            tx.connection().execute("INSERT INTO workflow_definition_apply_receipts(session_id,binding_json) VALUES (?1,?2)", params![intent.session_id.as_str(), binding]).map_err(backend)?;
            Ok(DefinitionApplyRecord { intent: intent.clone(), settlement: None, fence: None })
        })
    }

    /// Read an owner's durable apply record, including after execution finishes.
    pub fn definition_apply(
        &self,
        session_id: &SessionId,
        owner: &str,
    ) -> Result<Option<DefinitionApplyRecord>, StoreError> {
        self.transaction(|tx| {
            session::load_owned(tx, session_id, owner)?.ok_or_else(conflict)?;
            read(tx, session_id)
        })
    }

    /// Atomically authenticate and bind the registry transaction before publication.
    pub fn fence_definition_apply(
        &self,
        intent: &DefinitionApplyIntent,
        transaction_id: &str,
    ) -> Result<(), StoreError> {
        validate_binding(intent)?;
        if transaction_id.is_empty() {
            return Err(conflict());
        }
        self.immediate_transaction(|tx| {
            authenticate(tx, intent)?;
            let record = read(tx, &intent.session_id)?.ok_or_else(conflict)?;
            if record.intent != *intent || record.settlement.is_some() { return Err(conflict()); }
            if let Some(existing) = record.fence { return if existing == transaction_id { Ok(()) } else { Err(conflict()) }; }
            tx.connection().execute("INSERT INTO workflow_definition_apply_fences(session_id,transaction_id) VALUES (?1,?2)", params![intent.session_id.as_str(), transaction_id]).map_err(backend)?;
            Ok(())
        })
    }

    /// Reject only an exact, unfenced intent. A fenced intent requires receipt recovery.
    pub fn reject_unfenced_definition_apply(
        &self,
        intent: &DefinitionApplyIntent,
        reason: &str,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        let result = DefinitionApplySettlement::Rejected {
            reason: reason.to_owned(),
        };
        validate_binding(intent)?;
        validate_settlement(intent, &result)?;
        self.immediate_transaction(|tx| {
            session::load_owned(tx, &intent.session_id, &intent.owner)?.ok_or_else(conflict)?;
            let record = read(tx, &intent.session_id)?.ok_or_else(conflict)?;
            if record.intent != *intent || record.fence.is_some() {
                return Err(conflict());
            }
            settle(tx, intent, &result)
        })
    }

    /// Settle a fenced operation after the caller verifies its exact registry receipt,
    /// or confirms an aborted publication from a successfully recovered registry session.
    pub fn settle_fenced_definition_apply(
        &self,
        intent: &DefinitionApplyIntent,
        transaction_id: &str,
        result: &DefinitionApplySettlement,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        validate_binding(intent)?;
        validate_settlement(intent, result)?;
        if matches!(result, DefinitionApplySettlement::Rejected { reason } if reason != "publication_aborted")
        {
            return Err(conflict());
        }
        self.immediate_transaction(|tx| {
            session::load_owned(tx, &intent.session_id, &intent.owner)?.ok_or_else(conflict)?;
            let record = read(tx, &intent.session_id)?.ok_or_else(conflict)?;
            if record.intent != *intent || record.fence.as_deref() != Some(transaction_id) {
                return Err(conflict());
            }
            settle(tx, intent, result)
        })
    }

    /// Compatibility entry point: only unfenced rejection is permitted.
    pub fn settle_definition_apply_recovery(
        &self,
        intent: &DefinitionApplyIntent,
        result: &DefinitionApplySettlement,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        self.settle_definition_apply(intent, result)
    }

    /// Compatibility entry point: only unfenced rejection is permitted.
    pub fn settle_definition_apply(
        &self,
        intent: &DefinitionApplyIntent,
        result: &DefinitionApplySettlement,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        match result {
            DefinitionApplySettlement::Rejected { reason } => {
                self.reject_unfenced_definition_apply(intent, reason)
            }
            DefinitionApplySettlement::Committed { .. } => Err(conflict()),
        }
    }
}

fn validate_settlement(
    intent: &DefinitionApplyIntent,
    result: &DefinitionApplySettlement,
) -> Result<(), StoreError> {
    match result {
        DefinitionApplySettlement::Committed { new_revision }
            if new_revision != &intent.new_revision =>
        {
            return Err(conflict());
        }
        DefinitionApplySettlement::Rejected { reason } if reason.is_empty() => {
            return Err(conflict());
        }
        _ => (),
    }
    Ok(())
}

fn settle(
    tx: &Tx<'_>,
    intent: &DefinitionApplyIntent,
    result: &DefinitionApplySettlement,
) -> Result<DefinitionApplyRecord, StoreError> {
    let mut record = read(tx, &intent.session_id)?.ok_or_else(conflict)?;
    if record.intent != *intent {
        return Err(conflict());
    }
    if let Some(existing) = &record.settlement {
        if existing != result {
            return Err(conflict());
        }
        return Ok(record);
    }
    let json = serde_json::to_string(result).map_err(backend)?;
    tx.connection().execute("UPDATE workflow_definition_apply_receipts SET result_json=?2 WHERE session_id=?1 AND result_json IS NULL", params![intent.session_id.as_str(),json]).map_err(backend)?;
    record.settlement = Some(result.clone());
    Ok(record)
}

mod local;
