//! Deterministic retry policy helpers.

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Retry policy for a single workflow step.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RetryPolicy {
    pub max_attempts: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_delay_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub multiplier: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_delay_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub jitter: Option<RetryJitter>,
}

/// Jitter mode. A deterministic sample is injected by the caller.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RetryJitter {
    None,
    Deterministic,
}

/// Failure category used for retry decisions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RetryFailure {
    Transient,
    Timeout,
    Validation,
    Cancelled,
    PolicyBlocked,
    Permanent,
}

/// Whether a failed attempt may be retried before applying attempt limits.
#[must_use]
pub fn is_retryable(failure: RetryFailure) -> bool {
    matches!(
        failure,
        RetryFailure::Transient | RetryFailure::Timeout | RetryFailure::Validation
    )
}

/// Check both failure classification and the configured total attempt limit.
#[must_use]
pub fn should_retry(policy: &RetryPolicy, completed_attempts: u32, failure: RetryFailure) -> bool {
    completed_attempts > 0 && completed_attempts < policy.max_attempts && is_retryable(failure)
}

/// Invalid retry configuration or injected sample.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum RetryError {
    #[error("invalid retry policy")]
    InvalidPolicy,
    #[error("retry jitter sample must be below 10000")]
    InvalidJitter,
    #[error("retry attempt must be positive")]
    InvalidAttempt,
}

/// Validate authored retry ranges and effective defaults.
pub fn validate_retry_policy(policy: &RetryPolicy) -> Result<(), RetryError> {
    let initial = policy.initial_delay_ms.unwrap_or(1000);
    let max = policy.max_delay_ms.unwrap_or(30000);
    let multiplier = policy.multiplier.unwrap_or(2.0);
    if !(1..=10).contains(&policy.max_attempts)
        || initial > 3_600_000
        || max > 3_600_000
        || max < initial
        || !multiplier.is_finite()
        || !(1.0..=10.0).contains(&multiplier)
    {
        return Err(RetryError::InvalidPolicy);
    }
    Ok(())
}

/// Compute a capped exponential delay. The injected sample is in 0..10000;
/// deterministic jitter maps it to a factor in [0.5, 1.0).
pub fn retry_delay_ms(
    policy: &RetryPolicy,
    attempt: u32,
    jitter_sample: u16,
) -> Result<u64, RetryError> {
    validate_retry_policy(policy)?;
    if attempt == 0 {
        return Err(RetryError::InvalidAttempt);
    }
    if jitter_sample >= 10000 {
        return Err(RetryError::InvalidJitter);
    }
    let initial = policy.initial_delay_ms.unwrap_or(1000);
    let cap = policy.max_delay_ms.unwrap_or(30000);
    let multiplier = policy.multiplier.unwrap_or(2.0);
    if initial == 0 {
        return Ok(0);
    }
    let exponent = i32::try_from(attempt.saturating_sub(1)).unwrap_or(i32::MAX);
    let base = ((initial as f64) * multiplier.powi(exponent)).min(cap as f64);
    let factor = if policy.jitter == Some(RetryJitter::Deterministic) {
        0.5 + f64::from(jitter_sample) / 20000.0
    } else {
        1.0
    };
    Ok((base * factor).floor() as u64)
}

/// Details persisted in the retry diagnostics suffix.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RetryDiagnostics {
    pub attempts: u32,
    pub stop_reason: String,
    pub elapsed_ms: u64,
    pub timeout_kind: Option<String>,
    pub effect_outcome: Option<String>,
    pub queue_wait_ms: Option<u64>,
}

/// Canonical retry annotation attached to diagnostics, including its leading space.
#[must_use]
pub fn retry_suffix(details: &RetryDiagnostics) -> String {
    let mut suffix = format!(
        " [rielaRetry attempts={} stopReason={} elapsedMs={}",
        details.attempts, details.stop_reason, details.elapsed_ms
    );
    if let Some(value) = &details.timeout_kind {
        suffix.push_str(&format!(" timeoutKind={value}"));
    }
    if let Some(value) = &details.effect_outcome {
        suffix.push_str(&format!(" effectOutcome={value}"));
    }
    if let Some(value) = details.queue_wait_ms {
        suffix.push_str(&format!(" queueWaitMs={value}"));
    }
    suffix.push(']');
    suffix
}

/// Classifies a template reference without interpreting dynamic placeholders.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TemplateReference<'a> {
    Literal(&'a str),
    Dynamic,
}

/// Identify literal dependency names that can be checked before execution.
#[must_use]
pub fn classify_template_reference(value: &str) -> TemplateReference<'_> {
    if value.contains("{{") || value.contains("}}") {
        TemplateReference::Dynamic
    } else {
        TemplateReference::Literal(value)
    }
}

/// Collect simple dotted template paths recursively in deterministic object-key order.
#[must_use]
pub fn template_reference_paths(value: &serde_json::Value) -> Vec<String> {
    fn visit(value: &serde_json::Value, out: &mut Vec<String>) {
        match value {
            serde_json::Value::String(text) => {
                let mut tail = text.as_str();
                while let Some(start) = tail.find("{{") {
                    tail = &tail[start + 2..];
                    let Some(end) = tail.find("}}") else { break };
                    let path = tail[..end].trim();
                    if !path.is_empty()
                        && path.bytes().all(|byte| {
                            byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-')
                        })
                    {
                        out.push(path.to_owned());
                    }
                    tail = &tail[end + 2..];
                }
            }
            serde_json::Value::Array(values) => {
                for value in values {
                    visit(value, out);
                }
            }
            serde_json::Value::Object(values) => {
                for value in values.values() {
                    visit(value, out);
                }
            }
            _ => {}
        }
    }
    let mut paths = Vec::new();
    visit(value, &mut paths);
    paths
}

/// Return the upstream payload field referenced by a template path, if any.
/// Config templates may reference plugin input names as local context.
#[must_use]
pub fn payload_field(
    path: &str,
    input_keys: Option<&std::collections::BTreeSet<String>>,
) -> Option<String> {
    let parts: Vec<_> = path.split('.').filter(|part| !part.is_empty()).collect();
    let first = *parts.first()?;
    match first {
        "inbox" => {
            if parts.len() > 4 && parts[..4] == ["inbox", "latest", "output", "payload"] {
                Some(parts[4].to_owned())
            } else {
                None
            }
        }
        "input" => {
            if parts.len() <= 1 || matches!(parts[1], "_rielaInput" | "upstream" | "runtime") {
                None
            } else {
                Some(parts[1].to_owned())
            }
        }
        "event" | "workflowInput" | "runtime" | "upstream" | "_rielaInput" | "workflowId"
        | "stepId" | "nodeId" | "addonName" | "pluginName" => None,
        _ if input_keys.is_some_and(|keys| keys.contains(first)) => None,
        _ => Some(first.to_owned()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn capped_backoff_and_classification_are_deterministic() {
        let policy = RetryPolicy {
            max_attempts: 5,
            initial_delay_ms: Some(100),
            max_delay_ms: Some(1000),
            multiplier: Some(2.0),
            jitter: Some(RetryJitter::Deterministic),
        };
        assert_eq!(retry_delay_ms(&policy, 1, 0), Ok(50));
        assert_eq!(retry_delay_ms(&policy, 3, 5000), Ok(300));
        assert_eq!(retry_delay_ms(&policy, u32::MAX, 0), Ok(500));
        assert_eq!(
            retry_delay_ms(&policy, 1, 10000),
            Err(RetryError::InvalidJitter)
        );
        let zero = RetryPolicy {
            initial_delay_ms: Some(0),
            ..policy.clone()
        };
        assert_eq!(retry_delay_ms(&zero, u32::MAX, 0), Ok(0));
        assert_eq!(
            retry_suffix(&RetryDiagnostics {
                attempts: 2,
                stop_reason: "step-deadline".into(),
                elapsed_ms: 10,
                timeout_kind: Some("step-deadline".into()),
                effect_outcome: Some("unknown".into()),
                queue_wait_ms: Some(3)
            }),
            " [rielaRetry attempts=2 stopReason=step-deadline elapsedMs=10 timeoutKind=step-deadline effectOutcome=unknown queueWaitMs=3]"
        );
        assert!(is_retryable(RetryFailure::Transient));
        assert!(!is_retryable(RetryFailure::Cancelled));
        assert_eq!(
            classify_template_reference("noko/git-commit"),
            TemplateReference::Literal("noko/git-commit")
        );
        assert_eq!(
            classify_template_reference("{{ plugin }}"),
            TemplateReference::Dynamic
        );
    }
}
