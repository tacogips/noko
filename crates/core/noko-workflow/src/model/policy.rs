//! Stall-recovery configuration, resolution, and handover templates.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use thiserror::Error;

/// Stall handling strategy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StallStrategy {
    /// Send a follow-up message before replacing the session.
    #[default]
    Nudge,
    /// Replace the stalled attempt.
    Rerun,
}

/// Optional overrides, resolved separately at each configuration boundary.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StallRecoveryPolicy {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub check_interval_seconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stall_threshold_seconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nudge_grace_seconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub strategy: Option<StallStrategy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nudge_prompt: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_nudges: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_handover_restarts: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handover_prompt_template: Option<String>,
}

/// Fully materialized policy used at execution preflight.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedStallPolicy {
    pub enabled: bool,
    pub check_interval_seconds: u64,
    pub stall_threshold_seconds: u64,
    pub nudge_grace_seconds: u64,
    pub strategy: StallStrategy,
    pub nudge_prompt: String,
    pub max_nudges: u32,
    pub max_handover_restarts: u32,
    pub handover_prompt_template: String,
}

/// Default prompt includes all context available to the runner.
pub const DEFAULT_HANDOVER_TEMPLATE: &str = "{{ original_prompt }}\nStep: {{ step_id }}\nNode: {{ node_id }}\nNudges: {{ consecutive_nudges }}\nRestart: {{ handover_restart_index }}\nPrevious execution: {{ previous_execution_id }}\nRecent events: {{ recent_events }}\nWorkspace: {{ workspace_summary }}";

/// Merge fields with request, step, node, defaults, then built-in precedence.
#[must_use]
pub fn resolve_stall_recovery(
    defaults: Option<&StallRecoveryPolicy>,
    node: Option<&StallRecoveryPolicy>,
    step: Option<&StallRecoveryPolicy>,
    request: Option<&StallRecoveryPolicy>,
) -> ResolvedStallPolicy {
    let layers = [request, step, node, defaults];
    macro_rules! field {
        ($name:ident, $fallback:expr) => {
            layers
                .iter()
                .flatten()
                .find_map(|p| p.$name.clone())
                .unwrap_or_else(|| $fallback)
        };
    }
    ResolvedStallPolicy {
        enabled: field!(enabled, false),
        check_interval_seconds: field!(check_interval_seconds, 30),
        stall_threshold_seconds: field!(stall_threshold_seconds, 180),
        nudge_grace_seconds: field!(nudge_grace_seconds, 90),
        strategy: field!(strategy, StallStrategy::Nudge),
        nudge_prompt: field!(nudge_prompt, "continue".to_owned()),
        max_nudges: field!(max_nudges, 2),
        max_handover_restarts: field!(max_handover_restarts, 2),
        handover_prompt_template: field!(
            handover_prompt_template,
            DEFAULT_HANDOVER_TEMPLATE.to_owned()
        ),
    }
}

/// Configuration or template validation failure.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum StallPolicyError {
    #[error("{0} is below its minimum")]
    BelowMinimum(&'static str),
    #[error("nudge prompt must not be blank")]
    BlankNudgePrompt,
    #[error("stall threshold must be at least the check interval")]
    ThresholdBelowInterval,
    #[error("invalid handover template: {0}")]
    InvalidTemplate(String),
    #[error("missing handover field: {0}")]
    MissingField(String),
}

/// Check field-local constraints without rejecting overridable combinations.
pub fn validate_stall_policy_fields(policy: &StallRecoveryPolicy) -> Result<(), StallPolicyError> {
    for (name, value, minimum) in [
        ("checkIntervalSeconds", policy.check_interval_seconds, 5),
        ("stallThresholdSeconds", policy.stall_threshold_seconds, 5),
        ("nudgeGraceSeconds", policy.nudge_grace_seconds, 1),
    ] {
        if value.is_some_and(|value| value < minimum) {
            return Err(StallPolicyError::BelowMinimum(name));
        }
    }
    if policy
        .nudge_prompt
        .as_ref()
        .is_some_and(|s| s.trim().is_empty())
    {
        return Err(StallPolicyError::BlankNudgePrompt);
    }
    if let Some(template) = &policy.handover_prompt_template {
        validate_handover_template(template)?;
    }
    Ok(())
}

/// Check the cross-field invariant after all overrides have been merged.
pub fn validate_resolved_stall_policy(
    policy: &ResolvedStallPolicy,
) -> Result<(), StallPolicyError> {
    if policy.stall_threshold_seconds < policy.check_interval_seconds {
        return Err(StallPolicyError::ThresholdBelowInterval);
    }
    Ok(())
}

fn canonical_field(field: &str) -> Option<&'static str> {
    match field {
        "original_prompt" | "originalPrompt" => Some("original_prompt"),
        "step_id" | "stepId" => Some("step_id"),
        "node_id" | "nodeId" => Some("node_id"),
        "consecutive_nudges" | "consecutiveNudges" => Some("consecutive_nudges"),
        "handover_restart_index" | "handoverRestartIndex" => Some("handover_restart_index"),
        "previous_execution_id" | "previousExecutionId" => Some("previous_execution_id"),
        "recent_events" | "recentEvents" => Some("recent_events"),
        "workspace_summary" | "workspaceSummary" => Some("workspace_summary"),
        _ => None,
    }
}

fn render(
    template: &str,
    values: Option<&BTreeMap<String, String>>,
) -> Result<String, StallPolicyError> {
    if template.trim().is_empty() {
        return Err(StallPolicyError::InvalidTemplate(
            "template is blank".into(),
        ));
    }
    let mut remainder = template;
    let mut result = String::new();
    while !remainder.is_empty() {
        let open = remainder.find("{{");
        let close = remainder.find("}}");
        if close.is_some_and(|c| open.is_none_or(|o| c < o)) {
            return Err(StallPolicyError::InvalidTemplate(
                "unexpected closing braces".into(),
            ));
        }
        let Some(open) = open else {
            result.push_str(remainder);
            break;
        };
        result.push_str(&remainder[..open]);
        remainder = &remainder[open + 2..];
        let end = remainder
            .find("}}")
            .ok_or_else(|| StallPolicyError::InvalidTemplate("unclosed placeholder".into()))?;
        let field = remainder[..end].trim();
        let canonical = canonical_field(field).ok_or_else(|| {
            StallPolicyError::InvalidTemplate(format!("unknown placeholder {field}"))
        })?;
        if let Some(values) = values {
            let value = values
                .get(canonical)
                .ok_or_else(|| StallPolicyError::MissingField(canonical.into()))?;
            result.push_str(value);
        }
        remainder = &remainder[end + 2..];
    }
    Ok(result)
}

/// Validate the strict placeholder grammar and allowed field names.
pub fn validate_handover_template(template: &str) -> Result<(), StallPolicyError> {
    render(template, None).map(|_| ())
}

/// Render a template with canonical snake-case keys.
pub fn render_handover_template(
    template: &str,
    values: &BTreeMap<String, String>,
) -> Result<String, StallPolicyError> {
    render(template, Some(values))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pinned_policy_bounds_hold_when_disabled() {
        for (interval, threshold, valid) in [
            (5, 10, true),
            (60, 45, false),
            (240, 300, true),
            (240, 180, false),
        ] {
            let defaults = StallRecoveryPolicy {
                enabled: Some(false),
                check_interval_seconds: Some(interval),
                ..Default::default()
            };
            let node = StallRecoveryPolicy {
                stall_threshold_seconds: Some(threshold),
                ..Default::default()
            };
            let resolved = resolve_stall_recovery(Some(&defaults), Some(&node), None, None);
            assert_eq!(validate_resolved_stall_policy(&resolved).is_ok(), valid);
        }
        for policy in [
            StallRecoveryPolicy {
                enabled: Some(false),
                check_interval_seconds: Some(4),
                ..Default::default()
            },
            StallRecoveryPolicy {
                enabled: Some(false),
                stall_threshold_seconds: Some(4),
                ..Default::default()
            },
            StallRecoveryPolicy {
                enabled: Some(false),
                nudge_grace_seconds: Some(0),
                ..Default::default()
            },
            StallRecoveryPolicy {
                enabled: Some(false),
                nudge_prompt: Some("  ".into()),
                ..Default::default()
            },
            StallRecoveryPolicy {
                enabled: Some(false),
                handover_prompt_template: Some("{{unknown}}".into()),
                ..Default::default()
            },
        ] {
            assert!(validate_stall_policy_fields(&policy).is_err());
        }
    }

    #[test]
    fn field_overrides_and_resolved_cross_check() {
        let defaults = StallRecoveryPolicy {
            check_interval_seconds: Some(240),
            ..Default::default()
        };
        let node = StallRecoveryPolicy {
            stall_threshold_seconds: Some(300),
            ..Default::default()
        };
        let request = StallRecoveryPolicy {
            stall_threshold_seconds: Some(45),
            ..Default::default()
        };
        assert!(validate_stall_policy_fields(&defaults).is_ok());
        assert!(
            validate_resolved_stall_policy(&resolve_stall_recovery(
                Some(&defaults),
                Some(&node),
                None,
                None
            ))
            .is_ok()
        );
        assert_eq!(
            validate_resolved_stall_policy(&resolve_stall_recovery(
                Some(&defaults),
                Some(&node),
                None,
                Some(&request)
            )),
            Err(StallPolicyError::ThresholdBelowInterval)
        );
        assert_eq!(
            validate_resolved_stall_policy(&resolve_stall_recovery(
                Some(&defaults),
                None,
                None,
                None
            )),
            Err(StallPolicyError::ThresholdBelowInterval)
        );
    }

    #[test]
    fn templates_are_strict_and_support_aliases() {
        let fields = BTreeMap::from([("step_id".to_owned(), "step-a".to_owned())]);
        assert_eq!(
            render_handover_template("{{ stepId }}", &fields).as_deref(),
            Ok("step-a")
        );
        assert!(validate_handover_template("{{ missing }}").is_err());
        assert!(validate_handover_template("{{ step_id").is_err());
        assert!(validate_handover_template("  ").is_err());
        assert!(validate_handover_template(DEFAULT_HANDOVER_TEMPLATE).is_ok());
    }
}

#[cfg(test)]
mod formal_default_regression {
    #[test]
    fn stall_recovery_is_disabled_by_default() {
        assert!(!super::resolve_stall_recovery(None, None, None, None).enabled);
    }
}
