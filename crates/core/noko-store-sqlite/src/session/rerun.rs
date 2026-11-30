//! Validation of the authoritative read set for rerun history.
use super::load_owned;
use crate::tx::Tx;
use noko_session::{
    ExecutionId, ExecutionStatus, ImportedExecutionSource, RerunCommit, SessionSnapshot,
    SessionStatus, StepExecution, StoreError,
};
use std::collections::{BTreeMap, BTreeSet};

fn conflict() -> StoreError {
    StoreError::InvocationConflict
}

fn unique_execution<'a>(
    snapshot: &'a SessionSnapshot,
    id: &ExecutionId,
) -> Result<&'a StepExecution, StoreError> {
    let mut matches = snapshot
        .executions
        .iter()
        .filter(|execution| &execution.execution_id == id);
    let execution = matches.next().ok_or_else(conflict)?;
    if matches.next().is_some() {
        return Err(conflict());
    }
    Ok(execution)
}

fn normalized_output(execution: &StepExecution) -> Option<serde_json::Value> {
    let mut output = execution.accepted_output.clone()?;
    if let Some(object) = output.as_object_mut() {
        object.remove("runtimeFinalizationToken");
    }
    Some(output)
}

fn check_link(
    current: &SessionSnapshot,
    execution: &StepExecution,
    previous: &SessionSnapshot,
    source: &ImportedExecutionSource,
) -> Result<(), StoreError> {
    let prior = unique_execution(previous, &source.execution_id)?;
    if execution.status != ExecutionStatus::Completed
        || prior.status != ExecutionStatus::Completed
        || execution.accepted_output.is_none()
        || prior.accepted_output.is_none()
        || execution.step_id != prior.step_id
        || execution.node_id != prior.node_id
        || execution.attempt != prior.attempt
        || execution.input_snapshot != prior.input_snapshot
        || normalized_output(execution) != normalized_output(prior)
    {
        return Err(conflict());
    }
    let messages: Vec<_> = current
        .messages
        .iter()
        .filter(|message| message.source_step_execution_id == execution.execution_id)
        .collect();
    let older: Vec<_> = previous
        .messages
        .iter()
        .filter(|message| message.source_step_execution_id == prior.execution_id)
        .collect();
    if messages.len() != older.len() || messages.len() != source.communication_ids.len() {
        return Err(conflict());
    }
    let mut seen = BTreeSet::new();
    for message in messages {
        let old_id = source
            .communication_ids
            .get(&message.communication_id)
            .ok_or_else(conflict)?;
        if !seen.insert(old_id) {
            return Err(conflict());
        }
        let old = older
            .iter()
            .find(|old| &old.communication_id == old_id)
            .ok_or_else(conflict)?;
        let mut normalized = message.clone();
        normalized.communication_id = old_id.clone();
        normalized.source_step_execution_id = prior.execution_id.clone();
        if &normalized != *old {
            return Err(conflict());
        }
    }
    Ok(())
}

pub(super) fn validate_read_set(
    tx: &Tx<'_>,
    commit: &RerunCommit,
    source: &SessionSnapshot,
) -> Result<(), StoreError> {
    // Preparation removes any previous base and records a new one only when
    // findings were applied for this target.
    if !commit.preserve_history
        && matches!(
            source.status,
            SessionStatus::Created | SessionStatus::Running
        )
        && commit
            .destination
            .metadata
            .get("_nokoReviewOverlayBase")
            .and_then(serde_json::Value::as_object)
            .is_some_and(|base| {
                base.contains_key("priorReviewFindings") || base.contains_key("priorReviewFeedback")
            })
    {
        return Err(conflict());
    }
    let lineage = commit
        .destination
        .recovery_lineage
        .as_ref()
        .ok_or_else(conflict)?;
    if lineage.entry_mode != noko_workflow::loop_evidence::EntryMode::Rerun
        || lineage.source_session_id.as_deref() != Some(source.session_id.as_str())
        || (commit.preserve_history
            && lineage.parent_session_id.as_deref().is_some_and(|parent| {
                Some(parent)
                    != commit
                        .destination
                        .parent_session_id
                        .as_ref()
                        .map(|id| id.as_str())
            }))
        || (commit.preserve_history
            && lineage
                .root_session_id
                .as_deref()
                .is_some_and(|root| root != commit.destination.root_session_id.as_str()))
    {
        return Err(conflict());
    }
    let mut expected = BTreeMap::new();
    for ancestor in &commit.expected_ancestors {
        if ancestor.session_id == source.session_id
            || expected.insert(&ancestor.session_id, ancestor).is_some()
        {
            return Err(conflict());
        }
        let (name, actual) =
            load_owned(tx, &ancestor.session_id, &commit.owner)?.ok_or(StoreError::NotFound)?;
        if name != commit.workflow_name
            || actual.workflow_id != source.workflow_id
            || actual != *ancestor
        {
            return Err(conflict());
        }
    }
    let selected: BTreeSet<_> = commit.selected_execution_ids.iter().collect();
    if selected.len() != commit.selected_execution_ids.len() {
        return Err(conflict());
    }
    if (!commit.preserve_history && !selected.is_empty())
        || (commit.preserve_history
            && (commit.destination.parent_session_id.as_ref() != Some(&source.session_id)
                || commit.destination.root_session_id != source.root_session_id))
    {
        return Err(conflict());
    }
    if !commit.preserve_history {
        let mut ids = BTreeSet::new();
        for message in &commit.destination.messages {
            if !ids.insert(&message.communication_id)
                || source.messages.iter().filter(|old| *old == message).count() != 1
                || !source.executions.iter().any(|execution| {
                    execution.execution_id == message.source_step_execution_id
                        && execution.status == ExecutionStatus::Completed
                        && execution.accepted_output.is_some()
                })
            {
                return Err(conflict());
            }
        }
    }
    let mut imported = BTreeSet::new();
    let mut destination_ids = BTreeSet::new();
    let mut used = BTreeSet::new();
    let mut origins = BTreeSet::new();
    for execution in &source.executions {
        origins.insert(check_ancestry(
            source,
            &execution.execution_id,
            &expected,
            &mut used,
        )?);
    }
    let mut bindings = BTreeSet::new();
    for binding in &commit.expected_review_receipts {
        let key = (binding.session_id.clone(), binding.execution_id.clone());
        if !bindings.insert(key)
            || super::read_review_receipt(tx, &binding.session_id, &binding.execution_id)?
                != binding.receipt
        {
            return Err(conflict());
        }
    }
    if bindings != origins {
        return Err(conflict());
    }
    let review_ids: BTreeSet<_> = commit.review_execution_ids.iter().collect();
    if review_ids.len() != commit.review_execution_ids.len() {
        return Err(conflict());
    }
    for id in &commit.review_execution_ids {
        let execution = unique_execution(source, id)?;
        if execution.status != ExecutionStatus::Completed || execution.accepted_output.is_none() {
            return Err(conflict());
        }
        check_ancestry(source, id, &expected, &mut used)?;
    }
    for execution in &commit.destination.executions {
        if !destination_ids.insert(&execution.execution_id)
            || execution
                .accepted_output
                .as_ref()
                .and_then(|output| output.get("runtimeFinalizationToken"))
                .is_some()
        {
            return Err(conflict());
        }
        let origin = execution
            .imported_execution_source()
            .map_err(|_| conflict())?
            .ok_or_else(conflict)?;
        if origin.session_id != source.session_id || !imported.insert(origin.execution_id.clone()) {
            return Err(conflict());
        }
        check_link(&commit.destination, execution, source, &origin)?;
        check_ancestry(source, &origin.execution_id, &expected, &mut used)?;
    }
    if (commit.preserve_history
        && commit
            .destination
            .messages
            .iter()
            .any(|message| !destination_ids.contains(&message.source_step_execution_id)))
        || imported.len() != selected.len()
        || imported.iter().any(|id| !selected.contains(id))
        || used.len() != expected.len()
    {
        return Err(conflict());
    }
    Ok(())
}

fn check_ancestry<'a>(
    source: &'a SessionSnapshot,
    id: &ExecutionId,
    expected: &BTreeMap<&'a noko_session::SessionId, &'a SessionSnapshot>,
    used: &mut BTreeSet<&'a noko_session::SessionId>,
) -> Result<(noko_session::SessionId, ExecutionId), StoreError> {
    let mut current = source;
    let mut current_id = &unique_execution(source, id)?.execution_id;
    let mut visited = BTreeSet::new();
    loop {
        if !visited.insert((&current.session_id, current_id)) {
            return Err(conflict());
        }
        let execution = unique_execution(current, current_id)?;
        let Some(older) = execution
            .imported_execution_source()
            .map_err(|_| conflict())?
        else {
            return Ok((current.session_id.clone(), current_id.clone()));
        };
        let ancestor = *expected.get(&older.session_id).ok_or_else(conflict)?;
        check_link(current, execution, ancestor, &older)?;
        used.insert(&ancestor.session_id);
        current = ancestor;
        current_id = &unique_execution(ancestor, &older.execution_id)?.execution_id;
    }
}
