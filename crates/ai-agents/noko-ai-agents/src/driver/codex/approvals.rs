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
