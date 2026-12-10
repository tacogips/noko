//! Step inbox construction with structural payload deduplication.
use crate::model::{MessageLifecycleStatus, SessionSnapshot};
use noko_workflow::model::StepId;
use serde_json::{Map, Value, json};
use std::collections::BTreeSet;

/// An inbox cannot be constructed from a malformed snapshot.
#[derive(Debug, thiserror::Error)]
pub enum InboxError {
    #[error("session variables must be an object")]
    InvalidVariables,
}
/// Construct runtime variables and the `_rielaInput` envelope for a step.
pub fn resolve_inbox(snapshot: &SessionSnapshot, step: &StepId) -> Result<Value, InboxError> {
    let mut result = snapshot
        .variables
        .as_object()
        .cloned()
        .ok_or(InboxError::InvalidVariables)?;
    let mut selected: Vec<_> = snapshot
        .messages
        .iter()
        .filter(|message| {
            &message.to_step_id == step
                && message.lifecycle_status == MessageLifecycleStatus::Delivered
        })
        .collect();
    selected.sort_by_key(|message| message.created_order);
    let mut messages = Vec::with_capacity(selected.len());
    let mut seen = Vec::<(Value, usize)>::new();
    let mut sources = BTreeSet::new();
    let mut ids = Vec::new();
    for message in selected {
        ids.push(Value::String(message.communication_id.to_string()));
        sources.insert(message.from_step_id.to_string());
        let mut payload = message.payload.clone();
        if let Some((_, index)) = seen.iter().find(|(previous, _)| previous == &payload) {
            payload = json!({"$rielaSameAs":format!("/_rielaInput/messages/{index}/payload")});
        } else {
            seen.push((payload.clone(), messages.len()));
            if let Some(object) = payload.as_object_mut()
                && !object.contains_key("$rielaElidedKeys")
                && !object.contains_key("$rielaSameAs")
            {
                let keys: Vec<_> = object
                    .iter()
                    .filter(|(key, value)| {
                        key.as_str() != "_rielaInput" && result.get(*key) == Some(*value)
                    })
                    .map(|(key, _)| key.clone())
                    .collect();
                if !keys.is_empty() {
                    for key in &keys {
                        object.remove(key);
                    }
                    object.insert("$rielaElidedKeys".into(), json!(keys));
                }
            }
        }
        messages.push(json!({"communicationId": message.communication_id, "sourceStepId":message.from_step_id, "payload":payload}));
    }
    let mut envelope = Map::new();
    envelope.insert("communicationIds".into(), Value::Array(ids));
    envelope.insert("sourceStepIds".into(), json!(sources));
    envelope.insert("messages".into(), Value::Array(messages));
    envelope.insert("stepId".into(), json!(step));
    envelope.insert("workflowExecutionId".into(), json!(snapshot.session_id));
    result.insert("_rielaInput".into(), Value::Object(envelope));
    Ok(Value::Object(result))
}

/// Inputs a prompt renderer receives for one step, as Riela composes them.
///
/// `requestVariables` are the session variables. `resolvedInput` merges the
/// payload keys of the step's messages in creation order and adds the
/// `_rielaInput` envelope. Unlike [`resolve_inbox`] nothing is deduplicated;
/// the renderer applies its own prompt view.
pub fn resolve_prompt_input(
    snapshot: &SessionSnapshot,
    step: &StepId,
) -> Result<Value, InboxError> {
    if !snapshot.variables.is_object() {
        return Err(InboxError::InvalidVariables);
    }
    let mut selected: Vec<_> = snapshot
        .messages
        .iter()
        .filter(|message| &message.to_step_id == step)
        .collect();
    selected.sort_by(|a, b| {
        a.created_order
            .cmp(&b.created_order)
            .then_with(|| a.communication_id.cmp(&b.communication_id))
    });
    let mut merged = Map::new();
    let mut sources = Vec::<&str>::new();
    let mut ids = Vec::new();
    let mut messages = Vec::new();
    for message in selected {
        ids.push(json!(message.communication_id));
        if !sources.contains(&message.from_step_id.as_str()) {
            sources.push(message.from_step_id.as_str());
        }
        if let Some(payload) = message.payload.as_object() {
            merged.extend(payload.clone());
        }
        let mut entry = json!({
            "communicationId": message.communication_id,
            "workflowExecutionId": snapshot.session_id,
            "sourceStepExecutionId": message.source_step_execution_id,
            "deliveryKind": message.delivery_kind,
            "lifecycleStatus": message.lifecycle_status,
            "createdOrder": message.created_order,
            "fromStepId": message.from_step_id,
            "toStepId": message.to_step_id,
            "payload": message.payload,
        });
        if let Some(condition) = &message.transition_condition {
            entry["transitionCondition"] = json!(condition);
        }
        messages.push(entry);
    }
    let mut envelope = Map::new();
    envelope.insert("workflowExecutionId".into(), json!(snapshot.session_id));
    envelope.insert("stepId".into(), json!(step));
    envelope.insert("communicationIds".into(), Value::Array(ids));
    envelope.insert("sourceStepIds".into(), json!(sources));
    if let Some(latest) = messages.last() {
        envelope.insert("latest".into(), latest.clone());
    }
    envelope.insert("messages".into(), Value::Array(messages));
    merged.insert("_rielaInput".into(), Value::Object(envelope));
    Ok(json!({"requestVariables": snapshot.variables, "resolvedInput": merged}))
}

pub use noko_workflow::review_finding::ReviewFinding;
/// Select a step inbox for projection.
#[derive(Debug, Clone)]
pub struct ProjectionRequest {
    pub step_id: StepId,
}
/// A non-fatal projection issue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProjectionDiagnostic {
    pub path: String,
    pub message: String,
}
/// The projected inbox, extracted review findings, and diagnostics.
#[derive(Debug, Clone, PartialEq)]
pub struct Projection {
    pub input: Value,
    pub findings: Vec<ReviewFinding>,
    pub diagnostics: Vec<ProjectionDiagnostic>,
}
/// Projection failure.
#[derive(Debug, thiserror::Error)]
pub enum ProjectionError {
    /// Attachment could not be admitted by the host.
    #[error("invalid attachment")]
    InvalidAttachment,
    #[error(transparent)]
    Inbox(#[from] InboxError),
}
impl SessionSnapshot {
    /// Project a step inbox and extract review findings from the original messages.
    pub fn project(&self, request: &ProjectionRequest) -> Result<Projection, ProjectionError> {
        let input = resolve_inbox(self, &request.step_id)?;
        let mut findings = Vec::new();
        let mut diagnostics = Vec::new();
        for message in self.messages.iter().filter(|message| {
            message.to_step_id == request.step_id
                && message.lifecycle_status == MessageLifecycleStatus::Delivered
        }) {
            if let Some(value) = message.payload.get("findings") {
                match serde_json::from_value::<Vec<ReviewFinding>>(value.clone()) {
                    Ok(found) => findings.extend(found),
                    Err(error) => diagnostics.push(ProjectionDiagnostic {
                        path: format!("messages/{}/payload/findings", message.communication_id),
                        message: error.to_string(),
                    }),
                }
            }
        }
        Ok(Projection {
            input,
            findings,
            diagnostics,
        })
    }
}
