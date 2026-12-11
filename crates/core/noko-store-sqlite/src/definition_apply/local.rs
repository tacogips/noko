//! Local-operator apply is additive: terminal source sessions use a separately
//! authenticated path, while running in-session authentication remains unchanged.
use super::*;
use noko_session::{MessageDeliveryKind, MessageLifecycleStatus};

fn hash(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn commitment(value: &serde_json::Value) -> String {
    fn sorted(value: &serde_json::Value) -> serde_json::Value {
        match value {
            serde_json::Value::Array(values) => {
                serde_json::Value::Array(values.iter().map(sorted).collect())
            }
            serde_json::Value::Object(values) => {
                let mut keys: Vec<_> = values.keys().collect();
                keys.sort_unstable();
                let mut result = serde_json::Map::new();
                for key in keys {
                    result.insert(key.clone(), sorted(&values[key]));
                }
                serde_json::Value::Object(result)
            }
            other => other.clone(),
        }
    }
    hash(&serde_json::to_vec(&sorted(value)).unwrap_or_default())
}

fn validate_local_binding(i: &DefinitionApplyIntent) -> Result<(), StoreError> {
    if i.owner.is_empty()
        || i.origin_id.is_empty()
        || i.base_revision.is_empty()
        || i.registry_digest.is_empty()
        || i.new_revision.is_empty()
        || [&i.context_sha256, &i.proposal_sha256, &i.request_sha256]
            .iter()
            .any(|s| !valid_digest(s))
    {
        return Err(conflict());
    }
    Ok(())
}

fn authenticate_local_operator(
    tx: &Tx<'_>,
    i: &DefinitionApplyIntent,
    trusted_owner: &str,
) -> Result<(), StoreError> {
    if trusted_owner.is_empty() || i.owner != trusted_owner {
        return Err(conflict());
    }
    let (_, snapshot) =
        session::load_owned(tx, &i.session_id, trusted_owner)?.ok_or_else(conflict)?;
    let current = snapshot.executions.last().ok_or_else(conflict)?;
    if snapshot.session_id != snapshot.root_session_id
        || snapshot.parent_session_id.is_some()
        || snapshot.recovery_lineage.is_some()
        || !matches!(
            snapshot.status,
            SessionStatus::Failed | SessionStatus::Completed
        )
        || current.execution_id != i.execution_id
        || current.step_id != i.step_id
        || current.attempt != 1
    {
        return Err(conflict());
    }
    let delivered = |target: &StepId| {
        snapshot
            .messages
            .iter()
            .filter(|m| {
                &m.to_step_id == target
                    && m.lifecycle_status == MessageLifecycleStatus::Delivered
                    && m.delivery_kind == MessageDeliveryKind::Direct
            })
            .collect::<Vec<_>>()
    };
    let proposals = delivered(&i.step_id);
    if proposals.len() != 1 {
        return Err(conflict());
    }
    let proposal = proposals[0];
    let contexts = delivered(&proposal.from_step_id);
    if contexts.len() != 1 {
        return Err(conflict());
    }
    let context = contexts[0];
    let verify_message = |message: &noko_session::WorkflowMessage| {
        snapshot.executions.iter().position(|e| {
            e.execution_id == message.source_step_execution_id
                && e.step_id == message.from_step_id
                && e.attempt == 1
                && e.status == ExecutionStatus::Completed
                && e.accepted_output.as_ref() == Some(&message.payload)
                && e.output_digest.as_deref() == Some(commitment(&message.payload).as_str())
        })
    };
    let context_index = verify_message(context).ok_or_else(conflict)?;
    let proposal_index = verify_message(proposal).ok_or_else(conflict)?;
    if context_index >= proposal_index
        || proposal_index >= snapshot.executions.len() - 1
        || hash(&serde_json::to_vec(&context.payload).map_err(backend)?) != i.context_sha256
        || hash(&serde_json::to_vec(&proposal.payload).map_err(backend)?) != i.proposal_sha256
    {
        return Err(conflict());
    }
    let derived = hash(
        &serde_json::to_vec(&serde_json::json!([
            i.session_id,
            proposal.source_step_execution_id,
            i.context_sha256,
            i.proposal_sha256,
            i.base_revision
        ]))
        .map_err(backend)?,
    );
    if i.operation_id != format!("cs-{}", &derived[..32]) {
        return Err(conflict());
    }
    let admission = session::admission::read(tx, &i.session_id)?.ok_or_else(conflict)?;
    let source = serde_json::json!({"originId":i.origin_id,"mutableRegistryDigest":i.registry_digest,"definitionRevision":i.base_revision});
    if admission.get("version").and_then(serde_json::Value::as_u64) != Some(3)
        || admission.get("workflowSource") != Some(&source)
    {
        return Err(conflict());
    }
    Ok(())
}

impl SqliteStore {
    /// Begin an apply for a terminal session owned by the trusted local operator.
    pub fn begin_local_definition_apply(
        &self,
        i: &DefinitionApplyIntent,
        owner: &str,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        validate_local_binding(i)?;
        self.immediate_transaction(|tx| {
            authenticate_local_operator(tx, i, owner)?;
            if let Some(record) = read(tx, &i.session_id)? {
                if record.intent != *i {
                    return Err(conflict());
                }
                return Ok(record);
            }
            let binding = serde_json::to_string(i).map_err(backend)?;
            tx.connection()
                .execute(
                    "INSERT INTO workflow_definition_apply_receipts(session_id,binding_json) \
                 VALUES (?1,?2)",
                    params![i.session_id.as_str(), binding],
                )
                .map_err(backend)?;
            Ok(DefinitionApplyRecord {
                intent: i.clone(),
                settlement: None,
                fence: None,
            })
        })
    }
    /// Bind the publication transaction to the authenticated local intent.
    pub fn fence_local_definition_apply(
        &self,
        i: &DefinitionApplyIntent,
        owner: &str,
        transaction_id: &str,
    ) -> Result<(), StoreError> {
        validate_local_binding(i)?;
        if transaction_id.is_empty() {
            return Err(conflict());
        }
        self.immediate_transaction(|tx| {
            authenticate_local_operator(tx, i, owner)?;
            let record = read(tx, &i.session_id)?.ok_or_else(conflict)?;
            if record.intent != *i || record.settlement.is_some() {
                return Err(conflict());
            }
            if let Some(existing) = record.fence {
                return if existing == transaction_id {
                    Ok(())
                } else {
                    Err(conflict())
                };
            }
            tx.connection()
                .execute(
                    "INSERT INTO workflow_definition_apply_fences(session_id,transaction_id) \
                 VALUES (?1,?2)",
                    params![i.session_id.as_str(), transaction_id],
                )
                .map_err(backend)?;
            Ok(())
        })
    }
    /// Reject an exact local intent only before its publication fence.
    pub fn reject_unfenced_local_definition_apply(
        &self,
        i: &DefinitionApplyIntent,
        owner: &str,
        reason: &str,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        validate_local_binding(i)?;
        let result = DefinitionApplySettlement::Rejected {
            reason: reason.to_owned(),
        };
        validate_settlement(i, &result)?;
        self.immediate_transaction(|tx| {
            authenticate_local_operator(tx, i, owner)?;
            let record = read(tx, &i.session_id)?.ok_or_else(conflict)?;
            if record.intent != *i || record.fence.is_some() {
                return Err(conflict());
            }
            settle(tx, i, &result)
        })
    }
    /// Settle a fenced local operation after verifying the registry receipt.
    pub fn settle_fenced_local_definition_apply(
        &self,
        i: &DefinitionApplyIntent,
        owner: &str,
        transaction_id: &str,
        result: &DefinitionApplySettlement,
    ) -> Result<DefinitionApplyRecord, StoreError> {
        validate_local_binding(i)?;
        validate_settlement(i, result)?;
        if matches!(result, DefinitionApplySettlement::Rejected { reason } if reason != "publication_aborted")
        {
            return Err(conflict());
        }
        self.immediate_transaction(|tx| {
            authenticate_local_operator(tx, i, owner)?;
            let record = read(tx, &i.session_id)?.ok_or_else(conflict)?;
            if record.intent != *i || record.fence.as_deref() != Some(transaction_id) {
                return Err(conflict());
            }
            settle(tx, i, result)
        })
    }
}
