//! Explicit host capability for a pinned, receipt-backed apply.
use super::{WorkflowOpsExecutor, apply_authority, context_authority, improve_apply, unauthorized};
use noko_registry::{
    mutable::{MutableError, PinOperation},
    service::RegistryService,
};
use noko_session::{AdapterError, NodeOutcome, PluginDispatchContext, PluginExecutionRequest};
use noko_store_sqlite::definition_apply::{DefinitionApplyIntent, DefinitionApplySettlement};
use noko_workflow::{model::WorkflowSourcePin, validate::ValidationContext};
use serde_json::{Value, json};
use std::{collections::BTreeSet, fmt::Write};

/// Injected trusted registry and validation policy. No production policy is implied.
pub(crate) struct ApplyPort<'a> {
    pub service: &'a RegistryService,
    pub validation: ValidationContext<'a>,
    pub active: &'a (dyn Fn(&str) -> bool + Send + Sync),
    pub excluded: &'a BTreeSet<String>,
    #[cfg(test)]
    pub fence_hook: &'a (dyn Fn(bool) + Send + Sync),
}
pub(super) fn hash(bytes: &[u8]) -> String {
    let mut value = String::new();
    for byte in ring::digest::digest(&ring::digest::SHA256, bytes).as_ref() {
        let _ = write!(value, "{byte:02x}");
    }
    value
}
pub(super) fn value_hash(value: &Value) -> Result<String, AdapterError> {
    let mut value = value.clone();
    value.sort_all_objects();
    Ok(hash(
        &serde_json::to_vec(&value).map_err(|_| unauthorized())?,
    ))
}
pub(super) fn operation(intent: &DefinitionApplyIntent) -> PinOperation {
    PinOperation {
        operation_id: intent.operation_id.clone(),
        owner: intent.owner.clone(),
        session_id: intent.session_id.to_string(),
        execution_id: intent.execution_id.to_string(),
        step_id: intent.step_id.to_string(),
        origin_id: intent.origin_id.clone(),
        base_revision: intent.base_revision.clone(),
        base_registry_digest: intent.registry_digest.clone(),
        request_sha256: intent.request_sha256.clone(),
        new_revision: intent.new_revision.clone(),
    }
}
pub(super) fn committed(
    service: &RegistryService,
    intent: &DefinitionApplyIntent,
    workflow: &str,
) -> Result<Option<String>, AdapterError> {
    let op = operation(intent);
    match service.pin_receipt(&op).map_err(|_| unauthorized())? {
        None => Ok(None),
        Some(receipt)
            if receipt.operation == op
                && receipt.workflow_id == workflow
                && !receipt.transaction_id.is_empty()
                && !receipt.after.is_empty() =>
        {
            Ok(Some(receipt.transaction_id))
        }
        Some(_) => Err(unauthorized()),
    }
}
/// Recover a previously settled operation through the configured host catalog.
/// New publication is unavailable until the store and registry share a fence.
pub(super) fn replay(
    host: &WorkflowOpsExecutor,
    request: &PluginExecutionRequest,
    context: PluginDispatchContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    context_authority::authenticate(host, request, context)?;
    if request.cancel.is_cancelled() || !request.attachments.is_empty() {
        return Err(unauthorized());
    }
    let identity = context.execution_identity.ok_or_else(unauthorized)?;
    let owner = host.owner.as_deref().ok_or_else(unauthorized)?;
    let store = host.store.as_ref().ok_or_else(unauthorized)?;
    let pin = host
        .grant
        .as_ref()
        .and_then(|grant| grant.pinned.as_ref())
        .ok_or_else(unauthorized)?;
    let loaded = store
        .load_owned_snapshot_with_admission(&identity.workflow_execution_id, owner)
        .map_err(|_| unauthorized())?
        .ok_or_else(unauthorized)?;
    let request_sha256 = value_hash(
        &json!({"input": request.input, "messages": loaded.snapshot.messages, "executions": loaded.snapshot.executions}),
    )?;
    let record = store
        .definition_apply(&identity.workflow_execution_id, owner)
        .map_err(|_| unauthorized())?
        .ok_or_else(unauthorized)?;
    let intent = &record.intent;
    if intent.execution_id != identity.step_execution_id
        || intent.step_id != *context.step_id
        || intent.operation_id != request.operation_id
        || intent.origin_id != pin.origin_id
        || intent.base_revision != pin.definition_revision
        || intent.registry_digest != pin.mutable_registry_digest
        || intent.request_sha256 != request_sha256
        || record.settlement
            != Some(DefinitionApplySettlement::Committed {
                new_revision: intent.new_revision.clone(),
            })
    {
        return Err(unauthorized());
    }
    let receipt = host
        .catalog
        .as_ref()
        .ok_or_else(unauthorized)?
        .pin_receipt(&operation(intent))
        .map_err(|_| unauthorized())?
        .ok_or_else(unauthorized)?;
    if receipt.operation != operation(intent)
        || receipt.workflow_id != context.workflow_id.as_str()
        || record.fence.as_deref() != Some(receipt.transaction_id.as_str())
        || receipt.after.is_empty()
        || request.cancel.is_cancelled()
    {
        return Err(unauthorized());
    }
    store
        .settle_fenced_definition_apply(
            intent,
            &receipt.transaction_id,
            &DefinitionApplySettlement::Committed {
                new_revision: intent.new_revision.clone(),
            },
        )
        .map_err(|_| unauthorized())?;
    if request.cancel.is_cancelled() {
        return Err(unauthorized());
    }
    Ok(NodeOutcome {
        output: json!({"status":"applied", "reason":null, "revision":intent.new_revision, "digest":intent.new_revision, "when":{"applied":true}}),
    })
}

/// Authenticates durable execution and publishes only through an operation-bound registry receipt.
pub(super) fn execute(
    host: &WorkflowOpsExecutor,
    port: &ApplyPort<'_>,
    request: &PluginExecutionRequest,
    context: PluginDispatchContext<'_>,
) -> Result<NodeOutcome, AdapterError> {
    if !host.authorized(
        "noko/improve-workflow-apply",
        request,
        context.workflow_id,
        context.execution_identity.is_some(),
    ) {
        return Err(unauthorized());
    }
    context_authority::authenticate(host, request, context)?;
    if request.cancel.is_cancelled() || !request.attachments.is_empty() {
        return Err(unauthorized());
    }
    let grant = host.grant.as_ref().ok_or_else(unauthorized)?;
    let pin = grant.pinned.as_ref().ok_or_else(unauthorized)?;
    let identity = context.execution_identity.ok_or_else(unauthorized)?;
    let store = host.store.as_ref().ok_or_else(unauthorized)?;
    let owner = host.owner.as_deref().ok_or_else(unauthorized)?;
    let source = WorkflowSourcePin {
        origin_id: pin.origin_id.clone(),
        mutable_registry_digest: pin.mutable_registry_digest.clone(),
        definition_revision: pin.definition_revision.clone(),
    };
    let loaded = store
        .load_owned_snapshot_with_admission(&identity.workflow_execution_id, owner)
        .map_err(|_| unauthorized())?
        .ok_or_else(unauthorized)?;
    // Bind the complete persisted provenance as well as the caller input. An exact
    // retry remains verifiable even after the pinned source has been replaced.
    let request_sha256 = value_hash(
        &json!({"input": request.input, "messages": loaded.snapshot.messages, "executions": loaded.snapshot.executions}),
    )?;
    if let Some(record) = store
        .definition_apply(&identity.workflow_execution_id, owner)
        .map_err(|_| unauthorized())?
    {
        let intent = &record.intent;
        if intent.execution_id != identity.step_execution_id
            || intent.step_id != *context.step_id
            || intent.operation_id != request.operation_id
            || intent.origin_id != source.origin_id
            || intent.base_revision != source.definition_revision
            || intent.registry_digest != source.mutable_registry_digest
            || intent.request_sha256 != request_sha256
        {
            return Err(unauthorized());
        }
        if let Some(transaction_id) = record.fence.as_deref() {
            let receipt_tx = committed(port.service, intent, context.workflow_id.as_str())?;
            let settlement = match receipt_tx {
                Some(ref found) if found == transaction_id => {
                    DefinitionApplySettlement::Committed {
                        new_revision: intent.new_revision.clone(),
                    }
                }
                None => DefinitionApplySettlement::Rejected {
                    reason: "publication_aborted".into(),
                },
                _ => return Err(unauthorized()),
            };
            store
                .settle_fenced_definition_apply(intent, transaction_id, &settlement)
                .map_err(|_| unauthorized())?;
            if matches!(settlement, DefinitionApplySettlement::Committed { .. }) {
                return Ok(NodeOutcome {
                    output: json!({"status":"applied", "reason":null, "revision":intent.new_revision, "digest":intent.new_revision, "when":{"applied":true}}),
                });
            }
            return Err(unauthorized());
        }
        if record.settlement.is_some()
            || committed(port.service, intent, context.workflow_id.as_str())?.is_some()
        {
            return Err(unauthorized());
        }
        // A crash before publication may safely resume only if the pin still opens
        // and the recomputed intent agrees exactly in begin_definition_apply.
    }
    let document = host
        .catalog
        .as_ref()
        .ok_or_else(unauthorized)?
        .open_pinned_definition(&source)
        .map_err(|_| unauthorized())?;
    let inputs = apply_authority::resolve(
        &document,
        &loaded.snapshot,
        context.step_id,
        &identity.step_execution_id,
    )?;
    let context_sha256 = value_hash(inputs.context)?;
    let proposal_sha256 = value_hash(inputs.proposal)?;
    let output = improve_apply::execute_with_writer(
        &|id| (port.active)(id),
        improve_apply::ApplyInvocation {
            grant,
            ceiling: &host.ceiling,
            owner,
            workflow: context.workflow_id,
            origin: host.origin.as_deref().ok_or_else(unauthorized)?,
            pinned: &document,
            context_step: &inputs.context_step,
            context_node: &inputs.context_node,
            context: inputs.context,
            proposal: inputs.proposal,
            extra_excluded: port.excluded,
            validation: &port.validation,
        },
        &|_, query, raw, replacement| {
            let intent = DefinitionApplyIntent {
                owner: owner.to_owned(),
                session_id: identity.workflow_execution_id.clone(),
                execution_id: identity.step_execution_id.clone(),
                step_id: context.step_id.clone(),
                operation_id: request.operation_id.clone(),
                origin_id: source.origin_id.clone(),
                base_revision: source.definition_revision.clone(),
                registry_digest: source.mutable_registry_digest.clone(),
                new_revision: hash(replacement),
                context_sha256: context_sha256.clone(),
                proposal_sha256: proposal_sha256.clone(),
                request_sha256: request_sha256.clone(),
            };
            publish_fenced(
                port,
                store,
                &intent,
                &source,
                query,
                raw,
                replacement,
                context.workflow_id.as_str(),
                &request.cancel,
            )
            .map_err(|_| unauthorized())
        },
    )?;
    Ok(NodeOutcome { output })
}

#[allow(clippy::too_many_arguments)]
pub(super) fn publish_fenced(
    port: &ApplyPort<'_>,
    store: &noko_store_sqlite::SqliteStore,
    intent: &DefinitionApplyIntent,
    source: &WorkflowSourcePin,
    query: &noko_registry::catalog::WorkflowQuery,
    raw: &[u8],
    replacement: &[u8],
    workflow_id: &str,
    cancel: &tokio_util::sync::CancellationToken,
) -> Result<String, AdapterError> {
    let record = store
        .begin_definition_apply(intent)
        .map_err(|_| unauthorized())?;
    if matches!(
        record.settlement,
        Some(DefinitionApplySettlement::Rejected { .. })
    ) {
        return Err(unauthorized());
    }
    let op = operation(intent);
    if record.fence.is_some() || committed(port.service, intent, workflow_id)?.is_some() {
        return Err(unauthorized());
    }
    let fence_failed = std::sync::atomic::AtomicBool::new(false);
    let receipt = port
        .service
        .update_definition_for_pin_with_receipt_fenced(
            source,
            &op,
            query,
            &|id| (port.active)(id),
            &|current| {
                if current
                    .authored_files
                    .get("workflow.json")
                    .map(String::as_bytes)
                    != Some(raw)
                {
                    return Err(MutableError::RegistryConflict);
                }
                Ok(replacement.to_vec())
            },
            &|transaction_id, operation| {
                #[cfg(test)]
                (port.fence_hook)(false);
                if cancel.is_cancelled() || operation != &op {
                    fence_failed.store(true, std::sync::atomic::Ordering::Relaxed);
                    return Err(MutableError::RegistryConflict);
                }
                store
                    .fence_definition_apply(intent, transaction_id)
                    .map_err(|_| {
                        fence_failed.store(true, std::sync::atomic::Ordering::Relaxed);
                        MutableError::RegistryConflict
                    })?;
                #[cfg(test)]
                (port.fence_hook)(true);
                Ok(())
            },
        )
        .map_err(|e| match e {
            noko_registry::catalog::CatalogError::Mutable(MutableError::RegistryConflict)
                if !fence_failed.load(std::sync::atomic::Ordering::Relaxed) =>
            {
                AdapterError("definition_conflict".into())
            }
            _ => unauthorized(),
        })?;
    if receipt.operation != op
        || receipt.workflow_id != workflow_id
        || receipt.transaction_id.is_empty()
        || receipt.after.is_empty()
    {
        return Err(unauthorized());
    }
    store
        .settle_fenced_definition_apply(
            intent,
            &receipt.transaction_id,
            &DefinitionApplySettlement::Committed {
                new_revision: intent.new_revision.clone(),
            },
        )
        .map_err(|_| unauthorized())?;
    Ok(intent.new_revision.clone())
}

#[cfg(all(test, unix))]
#[path = "apply_dispatch_tests.rs"]
mod tests;

#[cfg(test)]
mod value_hash_tests {
    #[test]
    fn value_hash_sorts_nested_objects() {
        let value: serde_json::Value =
            serde_json::from_str(r#"{"z":3,"a":{"z":2,"a":1}}"#).unwrap();
        assert_eq!(
            super::value_hash(&value).unwrap(),
            "d524029d89432adb98aea483212f81086e76e79bd54bb0d43a821a15acc5884e"
        );
    }
}
