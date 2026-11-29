//! Fail-closed translation of Codex approval replies.

use serde_json::{Value, json};

use crate::core::{PermissionDecision, PermissionMode, PermissionOption, PermissionOptionKind};

/// Translate a client decision only when it identifies an offered allow option.
/// Cancellation and unknown choices always decline.
pub fn approval_response(
    method: &str,
    mode: PermissionMode,
    options: &[PermissionOption],
    decision: &PermissionDecision,
    cancelled: bool,
) -> Option<Value> {
    let allowed = !cancelled
        && mode == PermissionMode::Ask
        && matches!(decision, PermissionDecision::Selected(id) if options.iter().any(|option| {
            option.id == *id && matches!(option.kind, PermissionOptionKind::AllowOnce | PermissionOptionKind::AllowAlways)
        }));
    match method {
        "item/commandExecution/requestApproval" | "item/fileChange/requestApproval" => {
            Some(json!({"decision": if allowed { "accept" } else { "denied" }}))
        }
        "execCommandApproval" | "applyPatchApproval" => {
            Some(json!({"decision": if allowed { "approved" } else { "denied" }}))
        }
        "item/permissions/requestApproval" => Some(if allowed {
            json!({"permissions": {}})
        } else {
            json!({"permissions": {}, "strictAutoReview": true})
        }),
        "item/tool/requestUserInput" => Some(json!({"answers": {}})),
        "item/tool/call" => Some(json!({"success": false, "contentItems": []})),
        _ => None,
    }
}

use crate::{core::PermissionPrompt, executor::ClientHandle};
use noko_acp::{conn::HandlerFuture, wire::RequestId};
use std::{
    collections::HashMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

// Only accept an empty response when the supplied form schema proves it valid.
fn accepts_empty_form(schema: Option<&Value>) -> bool {
    let Some(object) = schema.and_then(Value::as_object) else {
        return false;
    };
    if object.get("type").and_then(Value::as_str) != Some("object") {
        return false;
    }
    if object.keys().any(|key| {
        !matches!(
            key.as_str(),
            "$schema"
                | "title"
                | "description"
                | "type"
                | "properties"
                | "required"
                | "additionalProperties"
                | "minProperties"
                | "maxProperties"
        )
    }) {
        return false;
    }
    if object.get("properties").is_some_and(|value| {
        !value.as_object().is_some_and(|properties| {
            properties
                .values()
                .all(|schema| schema.is_boolean() || schema.is_object())
        })
    }) || object
        .get("additionalProperties")
        .is_some_and(|value| !value.is_boolean() && !value.is_object())
        || ["$schema", "title", "description"]
            .iter()
            .any(|key| object.get(*key).is_some_and(|value| !value.is_string()))
        || object
            .get("required")
            .is_some_and(|value| !value.as_array().is_some_and(Vec::is_empty))
        || object
            .get("minProperties")
            .is_some_and(|value| value.as_u64() != Some(0))
        || object
            .get("maxProperties")
            .is_some_and(|value| value.as_u64().is_none())
    {
        return false;
    }
    true
}

type ActiveRequests = Arc<Mutex<HashMap<RequestId, (u64, CancellationToken)>>>;

/// Concurrent, cancellable server-request approval dispatch for a connection handler.
#[derive(Default)]
pub struct ApprovalDispatcher {
    active: ActiveRequests,
    next_generation: AtomicU64,
}
struct Registration {
    active: ActiveRequests,
    id: RequestId,
    generation: u64,
}
impl Drop for Registration {
    fn drop(&mut self) {
        if let Ok(mut active) = self.active.lock()
            && active
                .get(&self.id)
                .is_some_and(|(generation, _)| *generation == self.generation)
        {
            active.remove(&self.id);
        }
    }
}
impl ApprovalDispatcher {
    /// Cancel a pending approval after the server resolves its request.
    pub fn resolved(&self, id: &RequestId) {
        if let Ok(mut active) = self.active.lock()
            && let Some((_, cancel)) = active.remove(id)
        {
            cancel.cancel();
        }
    }

    /// Return an independent request task, or `None` for an unknown method.
    pub fn dispatch(
        &self,
        id: RequestId,
        method: &str,
        params: Value,
        mode: PermissionMode,
        client: Arc<dyn ClientHandle>,
        connection_cancel: CancellationToken,
    ) -> Option<HandlerFuture> {
        let elicitation = method == "mcpServer/elicitation/request";
        let eligible_elicitation = elicitation
            && params.get("mode").and_then(Value::as_str) == Some("form")
            && params
                .pointer("/_meta/codex_approval_kind")
                .and_then(Value::as_str)
                == Some("mcp_tool_call");
        let empty_form_valid = accepts_empty_form(params.get("requestedSchema"));
        let options = vec![
            PermissionOption {
                id: "allow".into(),
                name: "Allow".into(),
                kind: PermissionOptionKind::AllowOnce,
            },
            PermissionOption {
                id: "deny".into(),
                name: "Deny".into(),
                kind: PermissionOptionKind::RejectOnce,
            },
        ];
        if !elicitation
            && approval_response(
                method,
                mode,
                &options,
                &PermissionDecision::Cancelled,
                false,
            )
            .is_none()
        {
            return None;
        }
        let method = method.to_owned();
        let cancel = connection_cancel.child_token();
        let generation = self.next_generation.fetch_add(1, Ordering::Relaxed);
        if let Ok(mut active) = self.active.lock() {
            if let Some((_, old)) = active.insert(id.clone(), (generation, cancel.clone())) {
                old.cancel();
            }
        } else {
            cancel.cancel();
        }
        let registration = Registration {
            active: self.active.clone(),
            id,
            generation,
        };
        let prompt = PermissionPrompt {
            tool_call_id: params
                .get("itemId")
                .and_then(Value::as_str)
                .unwrap_or("")
                .into(),
            title: params
                .get("reason")
                .or_else(|| params.get("message"))
                .and_then(Value::as_str)
                .unwrap_or("Codex approval")
                .into(),
            kind: None,
            options: options.clone(),
            raw_input: Some(params),
        };
        Some(Box::pin(async move {
            let _registration = registration;
            let immediate = matches!(
                method.as_str(),
                "item/tool/requestUserInput" | "item/tool/call"
            ) || (elicitation && !eligible_elicitation);
            let decision = if !immediate && mode == PermissionMode::Ask {
                tokio::select! { biased; () = cancel.cancelled() => PermissionDecision::Cancelled, result = client.request_permission(cancel.clone(), prompt) => result }
            } else {
                PermissionDecision::Cancelled
            };
            if elicitation {
                let allowed = !cancel.is_cancelled()
                    && eligible_elicitation
                    && empty_form_valid
                    && mode == PermissionMode::Ask
                    && matches!(&decision, PermissionDecision::Selected(id) if options.iter().any(|option| option.id == *id && matches!(option.kind, PermissionOptionKind::AllowOnce | PermissionOptionKind::AllowAlways)));
                Ok(if allowed {
                    json!({"action":"accept", "content":{}})
                } else {
                    json!({"action":"decline"})
                })
            } else {
                Ok(
                    approval_response(&method, mode, &options, &decision, cancel.is_cancelled())
                        .unwrap_or(Value::Null),
                )
            }
        }))
    }
}
