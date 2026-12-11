//! Durable, secret-free evidence for exact rerun history matching.

use ring::digest::{SHA256, digest};
use serde_json::{Value, json};

/// SHA-256 of recursively sorted JSON. Only commitments, never operands, are stored.
pub fn commitment(value: &Value) -> String {
    fn sorted(value: &Value) -> Value {
        match value {
            Value::Array(values) => Value::Array(values.iter().map(sorted).collect()),
            Value::Object(values) => {
                let mut keys: Vec<_> = values.keys().collect();
                keys.sort_unstable();
                let mut result = serde_json::Map::new();
                for key in keys {
                    result.insert(key.clone(), sorted(&values[key]));
                }
                Value::Object(result)
            }
            other => other.clone(),
        }
    }
    let bytes = serde_json::to_vec(&sorted(value)).unwrap_or_default();
    digest(&SHA256, &bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Return ordered inbox IDs only when the recorded envelope has exactly valid IDs.
pub fn recorded_ids(input: &Value) -> Option<Vec<String>> {
    let values = input
        .get("_rielaInput")?
        .get("communicationIds")?
        .as_array()?;
    let mut seen = std::collections::BTreeSet::new();
    values
        .iter()
        .map(|value| {
            let id = value.as_str()?;
            if id.is_empty() || !seen.insert(id.to_owned()) {
                return None;
            }
            Some(id.to_owned())
        })
        .collect()
}

/// Attach a complete contract only if the trusted exact input has a valid inbox.
pub fn attach(
    snapshot: &mut Value,
    workflow: &Value,
    payloads: &Value,
    input: &Value,
    variables: &Value,
) {
    let Some(ids) = recorded_ids(input) else {
        return;
    };
    if snapshot.is_null() {
        *snapshot = json!({});
    }
    let Some(object) = snapshot.as_object_mut() else {
        return;
    };
    object.insert("_rielaInput".into(), json!({"communicationIds": ids}));
    object.insert(
        "_rielaHistoryContract".into(),
        json!({
            "workflowDigest": commitment(workflow), "payloadDigest": commitment(payloads),
            "inputDigest": commitment(input), "variablesDigest": commitment(variables)
        }),
    );
}

/// Match all four commitments and strictly parse the recorded communication IDs.
#[must_use]
pub fn matches(
    snapshot: &Value,
    workflow: &Value,
    payloads: &Value,
    input: &Value,
    variables: &Value,
) -> bool {
    let Some(ids) = recorded_ids(snapshot) else {
        return false;
    };
    if recorded_ids(input).as_ref() != Some(&ids) {
        return false;
    }
    let Some(contract) = snapshot
        .get("_rielaHistoryContract")
        .and_then(Value::as_object)
    else {
        return false;
    };
    [
        ("workflowDigest", workflow),
        ("payloadDigest", payloads),
        ("inputDigest", input),
        ("variablesDigest", variables),
    ]
    .iter()
    .all(|(key, value)| {
        contract.get(*key).and_then(Value::as_str) == Some(commitment(value).as_str())
    })
}

/// Select the recorded inbox at an execution's historical time cut. The source is
/// never mutated and missing, duplicated, reordered, or untrusted evidence fails closed.
pub fn carried_inbox(
    source: &noko_session::SessionSnapshot,
    execution_index: usize,
) -> Option<Vec<noko_session::WorkflowMessage>> {
    use noko_session::{ExecutionStatus, MessageLifecycleStatus, SessionStatus};
    if matches!(
        source.status,
        SessionStatus::Created | SessionStatus::Running
    ) {
        return None;
    }
    let execution = source.executions.get(execution_index)?;
    if execution.imported_from().is_some() {
        return None;
    }
    let ids = recorded_ids(&execution.input_snapshot)?;
    let mut selected = Vec::with_capacity(ids.len());
    let mut previous_order = None;
    for id in ids {
        let mut found = source
            .messages
            .iter()
            .filter(|message| message.communication_id.as_str() == id);
        let message = found.next()?;
        if found.next().is_some()
            || message.to_step_id != execution.step_id
            || message.lifecycle_status != MessageLifecycleStatus::Delivered
            || previous_order.is_some_and(|order| order >= message.created_order)
            || !source.executions[..execution_index].iter().any(|prior| {
                prior.execution_id == message.source_step_execution_id
                    && prior.status == ExecutionStatus::Completed
                    && prior.accepted_output.is_some()
            })
        {
            return None;
        }
        previous_order = Some(message.created_order);
        selected.push(message.clone());
    }
    Some(selected)
}

/// Reconstruct and verify an execution's historical inbox against all commitments.
pub fn verify_execution(
    source: &noko_session::SessionSnapshot,
    execution_index: usize,
    workflow: &Value,
    payloads: &Value,
    variables: &Value,
) -> bool {
    let Some(messages) = carried_inbox(source, execution_index) else {
        return false;
    };
    let Some(execution) = source.executions.get(execution_index) else {
        return false;
    };
    let mut historical = source.clone();
    historical.messages = messages;
    historical.variables = variables.clone();
    let Ok(input) = noko_session::resolve_inbox(&historical, &execution.step_id) else {
        return false;
    };
    matches(
        &execution.input_snapshot,
        workflow,
        payloads,
        &input,
        variables,
    )
}

/// Validate a direct sequential accepted prefix before preserving it. This pure
/// seam returns source execution IDs; callers must still atomically fence source
/// and provenance and construct the destination before storage.
pub fn verified_prefix(
    source: &noko_session::SessionSnapshot,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &Value,
    variables: &Value,
    target: &noko_workflow::model::StepId,
) -> Option<Vec<noko_session::ExecutionId>> {
    verified_prefix_using(
        source,
        workflow,
        payloads,
        variables,
        target,
        |index, wf| verify_execution(source, index, wf, payloads, variables),
    )
}

fn verified_prefix_using(
    source: &noko_session::SessionSnapshot,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    _payloads: &Value,
    _variables: &Value,
    target: &noko_workflow::model::StepId,
    mut verify: impl FnMut(usize, &Value) -> bool,
) -> Option<Vec<noko_session::ExecutionId>> {
    use noko_session::{ExecutionStatus, SessionStatus};
    use noko_workflow::model::TransitionTarget;
    if source.status != SessionStatus::Failed
        || source.workflow_id != workflow.definition.authored().id
    {
        return None;
    }
    let target_index = source
        .executions
        .iter()
        .position(|execution| &execution.step_id == target)?;
    let mut seen = std::collections::BTreeSet::new();
    if source.executions[..=target_index].iter().any(|execution| {
        !workflow
            .steps
            .iter()
            .any(|step| step.step.id == execution.step_id && step.step.node_id == execution.node_id)
    }) {
        return None;
    }
    let prefix = &source.executions[..target_index];
    let workflow_value = serde_json::to_value(workflow.definition.authored()).ok()?;
    let mut path = prefix
        .iter()
        .map(|execution| &execution.step_id)
        .collect::<Vec<_>>();
    path.push(target);
    let entry = match source.metadata.get("_nokoEntryStep") {
        Some(value) => {
            let id = value.as_str()?;
            workflow
                .steps
                .iter()
                .find(|step| step.step.id.as_str() == id)
                .map(|step| &step.step.id)?
        }
        None => &workflow.steps.first()?.step.id,
    };
    if Some(entry) != path.first().copied() {
        return None;
    }
    for pair in path.windows(2) {
        if !workflow.definition.transitions().iter().any(|transition| &transition.from_step_id == pair[0] && matches!(&transition.target, TransitionTarget::Local { to_step_id, .. } | TransitionTarget::CrossWorkflow { resume_step_id: Some(to_step_id), .. } | TransitionTarget::Fanout { join_step_id: to_step_id, .. } if to_step_id == pair[1])) { return None; }
    }
    for (index, execution) in prefix.iter().enumerate() {
        if execution.status != ExecutionStatus::Completed
            || execution.accepted_output.is_none()
            || !seen.insert(&execution.step_id)
            || !verify(index, &workflow_value)
        {
            return None;
        }
    }
    Some(
        prefix
            .iter()
            .map(|execution| execution.execution_id.clone())
            .collect(),
    )
}

/// Exact source review read set and its derived target variables.
pub struct ReviewReplay {
    pub execution_ids: Vec<noko_session::ExecutionId>,
    pub ancestors: Vec<noko_session::SessionSnapshot>,
    pub receipt_bindings: Vec<noko_session::ReviewReceiptBinding>,
    pub variables: serde_json::Map<String, Value>,
}

/// Resolve accepted review outputs, retaining every source execution and ancestor read.
pub fn review_replay(
    store: &dyn noko_session::SessionStore,
    source: &noko_session::SessionSnapshot,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    target: &noko_workflow::model::StepId,
) -> Result<ReviewReplay, noko_session::StoreError> {
    use noko_session::{ExecutionStatus, StoreError};
    use noko_workflow::review_finding::{FindingSource, extract_findings, replay_variables};
    let invalid = || StoreError::InvalidHistory("review receipt or provenance invalid".into());
    let authored = workflow.definition.authored();
    if authored.id != source.workflow_id {
        return Err(invalid());
    }
    let workflow_digest = commitment(&serde_json::to_value(authored).map_err(|_| invalid())?);
    let mut ids = Vec::new();
    let mut ancestors = std::collections::BTreeMap::new();
    let mut bindings = std::collections::BTreeMap::new();
    let mut findings = Vec::new();
    for (index, execution) in source.executions.iter().enumerate() {
        let (origin, origin_index, chain) =
            resolve_origin(store, source, index).ok_or_else(invalid)?;
        let original = &origin.executions[origin_index];
        let receipt = store.review_receipt(&origin.session_id, &original.execution_id)?;
        bindings.insert(
            (origin.session_id.clone(), original.execution_id.clone()),
            noko_session::ReviewReceiptBinding {
                session_id: origin.session_id.clone(),
                execution_id: original.execution_id.clone(),
                receipt: receipt.clone(),
            },
        );
        for ancestor in chain {
            if let Some(existing) = ancestors.insert(ancestor.session_id.clone(), ancestor.clone())
                && existing != ancestor
            {
                return Err(invalid());
            }
        }
        let Some(receipt) = receipt else {
            continue;
        };
        if execution.status != ExecutionStatus::Completed
            || original.status != ExecutionStatus::Completed
        {
            return Err(invalid());
        }
        let output = original.accepted_output.as_ref().ok_or_else(invalid)?;
        let valid_gate = authored
            .loop_metadata
            .iter()
            .flat_map(|meta| &meta.gates)
            .filter(|gate| gate.id == receipt.gate_id && gate.step_id == original.step_id.as_str())
            .count()
            == 1;
        if !valid_gate
            || receipt.workflow_digest != workflow_digest
            || receipt.output_digest != commitment(output)
        {
            return Err(invalid());
        }
        let completed = original.completed_at.ok_or_else(invalid)?.to_rfc3339();
        findings.extend(extract_findings(&FindingSource {
            session_id: origin.session_id.as_str(),
            step_id: original.step_id.as_str(),
            execution_id: original.execution_id.as_str(),
            attempt: original.attempt,
            accepted_at: &completed,
            payload: output,
        }));
        ids.push(execution.execution_id.clone());
    }
    Ok(ReviewReplay {
        execution_ids: ids,
        ancestors: ancestors.into_values().collect(),
        receipt_bindings: bindings.into_values().collect(),
        variables: replay_variables(&findings, target.as_str()),
    })
}

/// Restore a previous review overlay and apply the findings for the current target.
/// Only the two review fields are read from persisted overlay metadata.
pub fn apply_review_overlay(
    variables: &mut Value,
    metadata: &mut Value,
    overlay: serde_json::Map<String, Value>,
) -> Result<(), noko_session::StoreError> {
    let invalid = || noko_session::StoreError::InvalidHistory("invalid review overlay".into());
    const OVERLAY_BASE: &str = "_nokoReviewOverlayBase";
    if let Some(base) = metadata
        .as_object_mut()
        .and_then(|object| object.remove(OVERLAY_BASE))
    {
        let base = base.as_object().ok_or_else(invalid)?;
        let values = variables.as_object_mut().ok_or_else(invalid)?;
        for (key, saved) in base {
            if !matches!(key.as_str(), "priorReviewFindings" | "priorReviewFeedback") {
                continue;
            }
            match saved.get("present").and_then(Value::as_bool) {
                Some(true) => {
                    values.insert(key.clone(), saved.get("value").ok_or_else(invalid)?.clone());
                }
                Some(false) => {
                    values.remove(key);
                }
                None => return Err(invalid()),
            }
        }
    }
    if !overlay.is_empty() {
        let values = variables.as_object_mut().ok_or_else(invalid)?;
        let mut base = serde_json::Map::new();
        for (key, value) in overlay {
            if !matches!(key.as_str(), "priorReviewFindings" | "priorReviewFeedback") {
                return Err(invalid());
            }
            let saved = match values.get(&key) {
                Some(value) => serde_json::json!({"present": true, "value": value}),
                None => serde_json::json!({"present": false}),
            };
            base.insert(key.clone(), saved);
            values.insert(key, value);
        }
        metadata
            .as_object_mut()
            .ok_or_else(invalid)?
            .insert(OVERLAY_BASE.into(), base.into());
    }
    Ok(())
}

/// Construct and atomically commit a rerun with a verified sequential prefix.
pub fn commit_preserved<S: noko_session::RerunStore + noko_session::SessionStore>(
    store: &S,
    source: &noko_session::SessionSnapshot,
    destination: noko_session::SessionSnapshot,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &Value,
    target: &noko_workflow::model::StepId,
    identity: (&str, &str),
) -> Result<noko_session::SessionSnapshot, noko_session::StoreError> {
    let commit = prepare_preserved(
        store,
        source,
        destination,
        workflow,
        payloads,
        target,
        identity,
    )?;
    store.commit_rerun(&commit)?;
    Ok(commit.destination)
}

/// Prepare a rerun with a verified sequential prefix without writing it to the store.
pub fn prepare_preserved<S: noko_session::RerunStore + noko_session::SessionStore>(
    store: &S,
    source: &noko_session::SessionSnapshot,
    mut destination: noko_session::SessionSnapshot,
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &Value,
    target: &noko_workflow::model::StepId,
    identity: (&str, &str),
) -> Result<noko_session::RerunCommit, noko_session::StoreError> {
    use noko_session::{CommunicationId, ExecutionId, RerunCommit, SessionStatus, StoreError};
    use std::collections::BTreeMap;
    let invalid = || StoreError::InvalidHistory("rerun evidence is unavailable or invalid".into());
    if destination.status != SessionStatus::Created
        || destination.workflow_id != source.workflow_id
        || destination.current_step_id.as_ref() != Some(target)
        || destination.parent_session_id.as_ref() != Some(&source.session_id)
        || destination.root_session_id != source.root_session_id
        || !destination.executions.is_empty()
        || !destination.messages.is_empty()
    {
        return Err(invalid());
    }
    let mut ancestors = BTreeMap::new();
    let selected = verified_prefix_using(
        source,
        workflow,
        payloads,
        &destination.variables,
        target,
        |index, wf| {
            let Some((origin, origin_index, chain)) = resolve_origin(store, source, index) else {
                return false;
            };
            if !verify_execution(&origin, origin_index, wf, payloads, &destination.variables) {
                return false;
            }
            for ancestor in chain {
                if let Some(existing) =
                    ancestors.insert(ancestor.session_id.clone(), ancestor.clone())
                    && existing != ancestor
                {
                    return false;
                }
            }
            true
        },
    )
    .ok_or_else(invalid)?;
    let target_index = source
        .executions
        .iter()
        .position(|e| &e.step_id == target)
        .ok_or_else(invalid)?;
    let target_messages = carried_inbox(source, target_index).ok_or_else(invalid)?;
    let mut expected_target: Vec<_> = source
        .messages
        .iter()
        .filter(|m| {
            selected.contains(&m.source_step_execution_id)
                && &m.to_step_id == target
                && m.lifecycle_status == noko_session::MessageLifecycleStatus::Delivered
        })
        .collect();
    expected_target.sort_by_key(|m| m.created_order);
    if target_messages
        .iter()
        .map(|m| &m.communication_id)
        .ne(expected_target.iter().map(|m| &m.communication_id))
    {
        return Err(invalid());
    }
    let mut execution_ids = BTreeMap::new();
    for id in &selected {
        execution_ids.insert(
            id.clone(),
            ExecutionId::new(uuid::Uuid::new_v4().to_string()).map_err(|_| invalid())?,
        );
    }
    for old_id in &selected {
        let original = source
            .executions
            .iter()
            .find(|e| &e.execution_id == old_id)
            .ok_or_else(invalid)?;
        let mut execution = original.clone();
        execution.execution_id = execution_ids.get(old_id).ok_or_else(invalid)?.clone();
        // Riela imports no usage: it must not count against this session's budget.
        execution.tokens = 0;
        if let Some(metadata) = execution.metadata.as_object_mut() {
            metadata.remove(crate::usage::USAGE_METADATA_KEY);
        }
        if let Some(output) = execution
            .accepted_output
            .as_mut()
            .and_then(Value::as_object_mut)
        {
            output.remove("runtimeFinalizationToken");
        }
        let mut communication_ids = BTreeMap::new();
        for original_message in source
            .messages
            .iter()
            .filter(|m| &m.source_step_execution_id == old_id)
        {
            let mut message = original_message.clone();
            message.communication_id =
                CommunicationId::new(uuid::Uuid::new_v4().to_string()).map_err(|_| invalid())?;
            message.source_step_execution_id = execution.execution_id.clone();
            communication_ids.insert(
                message.communication_id.clone(),
                original_message.communication_id.clone(),
            );
            destination.messages.push(message);
        }
        execution.set_imported_from(
            serde_json::to_value(noko_session::ImportedExecutionSource {
                session_id: source.session_id.clone(),
                execution_id: old_id.clone(),
                communication_ids,
                handover_id: None,
            })
            .map_err(|_| invalid())?,
        );
        destination.executions.push(execution);
    }
    let replay = review_replay(store, source, workflow, target)?;
    for ancestor in replay.ancestors {
        if let Some(existing) = ancestors.insert(ancestor.session_id.clone(), ancestor.clone())
            && existing != ancestor
        {
            return Err(invalid());
        }
    }
    apply_review_overlay(
        &mut destination.variables,
        &mut destination.metadata,
        replay.variables,
    )?;
    Ok(RerunCommit {
        expected_source: source.clone(),
        expected_ancestors: ancestors.into_values().collect(),
        selected_execution_ids: selected,
        review_execution_ids: replay.execution_ids,
        expected_review_receipts: replay.receipt_bindings,
        preserve_history: true,
        destination,
        owner: identity.0.to_owned(),
        workflow_name: identity.1.to_owned(),
    })
}

fn resolve_origin(
    store: &dyn noko_session::SessionStore,
    source: &noko_session::SessionSnapshot,
    index: usize,
) -> Option<(
    noko_session::SessionSnapshot,
    usize,
    Vec<noko_session::SessionSnapshot>,
)> {
    use noko_session::ExecutionStatus;
    let mut current = source.clone();
    let mut index = index;
    let mut visited = std::collections::BTreeSet::new();
    let mut ancestors = Vec::new();
    loop {
        let execution = current.executions.get(index)?;
        if !visited.insert((current.session_id.clone(), execution.execution_id.clone())) {
            return None;
        }
        let Some(origin) = execution.imported_execution_source().ok()? else {
            return Some((current, index, ancestors));
        };
        let previous = store.load(&origin.session_id).ok()?;
        if previous.workflow_id != source.workflow_id {
            return None;
        }
        let mut candidates = previous
            .executions
            .iter()
            .enumerate()
            .filter(|(_, e)| e.execution_id == origin.execution_id);
        let (prior_index, prior) = candidates.next()?;
        if candidates.next().is_some()
            || execution.status != ExecutionStatus::Completed
            || prior.status != ExecutionStatus::Completed
            || execution.step_id != prior.step_id
            || execution.node_id != prior.node_id
            || execution.attempt != prior.attempt
            || execution.input_snapshot != prior.input_snapshot
        {
            return None;
        }
        let normalize = |output: &Option<Value>| {
            let mut value = output.clone()?;
            if let Some(object) = value.as_object_mut() {
                object.remove("runtimeFinalizationToken");
            }
            Some(value)
        };
        if normalize(&execution.accepted_output).is_none()
            || normalize(&execution.accepted_output) != normalize(&prior.accepted_output)
        {
            return None;
        }
        let outgoing: Vec<_> = current
            .messages
            .iter()
            .filter(|m| m.source_step_execution_id == execution.execution_id)
            .collect();
        let older: Vec<_> = previous
            .messages
            .iter()
            .filter(|m| m.source_step_execution_id == prior.execution_id)
            .collect();
        if outgoing.len() != older.len() || outgoing.len() != origin.communication_ids.len() {
            return None;
        }
        let mut seen = std::collections::BTreeSet::new();
        for message in outgoing {
            let old_id = origin.communication_ids.get(&message.communication_id)?;
            if !seen.insert(old_id) {
                return None;
            }
            let mut normalized = message.clone();
            normalized.communication_id = old_id.clone();
            normalized.source_step_execution_id = prior.execution_id.clone();
            if !older.iter().any(|m| **m == normalized) {
                return None;
            }
        }
        index = prior_index;
        ancestors.push(previous.clone());
        current = previous;
    }
}
