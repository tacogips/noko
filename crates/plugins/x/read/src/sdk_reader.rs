//! Validation and request policy for read-only workflow invocations.

use std::time::Duration;

use serde_json::Value;

/// Provider failures either fail the step or become structured output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderFailure {
    /// Fail the workflow step.
    Fail,
    /// Return the provider failure as output.
    Output,
}

/// Validated workflow request policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WorkflowPolicy {
    /// Adapter-level retry count; the workflow owns retries.
    pub retries: u32,
    /// Timeout capped to the remaining step deadline.
    pub timeout: Duration,
    /// Handling of provider failures.
    pub provider_failure: ProviderFailure,
}

/// Validate the legacy or canonical reader form and derive its request policy.
pub fn validate(
    config: &Value,
    timeout: Duration,
    remaining: Duration,
) -> Result<WorkflowPolicy, &'static str> {
    let object = config.as_object().ok_or("config must be an object")?;
    let operation = object.get("operation");
    let template = object.get("queryTemplate");
    if operation.is_some() && template.is_some() {
        return Err("operation and queryTemplate are mutually exclusive");
    }
    match (operation, template) {
        (Some(Value::String(s)), None) if !s.trim().is_empty() => {}
        (None, Some(Value::String(s))) if !s.trim().is_empty() => {
            if ["arguments", "selection", "select"]
                .iter()
                .any(|key| object.contains_key(*key))
            {
                return Err("queryTemplate cannot be combined with arguments or selection");
            }
        }
        _ => return Err("operation or queryTemplate is required"),
    }
    let provider_failure = match object.get("providerFailure") {
        None => ProviderFailure::Fail,
        Some(Value::String(value)) if value == "fail" => ProviderFailure::Fail,
        Some(Value::String(value)) if value == "output" => ProviderFailure::Output,
        _ => return Err("invalid providerFailure"),
    };
    let timeout = timeout.min(remaining);
    if timeout.is_zero() {
        return Err("workflow deadline elapsed");
    }
    Ok(WorkflowPolicy {
        retries: 0,
        timeout,
        provider_failure,
    })
}

#[cfg(test)]
mod tests {
    use super::{ProviderFailure, validate};
    use serde_json::json;
    use std::time::Duration;

    #[test]
    fn template_output_pins_retries_and_deadline() {
        let policy = validate(
            &json!({"queryTemplate":"query { me }", "providerFailure":"output"}),
            Duration::from_secs(30),
            Duration::from_secs(2),
        )
        .unwrap();
        assert_eq!(policy.retries, 0);
        assert_eq!(policy.timeout, Duration::from_secs(2));
        assert_eq!(policy.provider_failure, ProviderFailure::Output);
    }

    #[test]
    fn template_conflicts_are_rejected() {
        for config in [
            json!({"queryTemplate":"q", "arguments":{}}),
            json!({"queryTemplate":"q", "operation":"me"}),
        ] {
            assert!(validate(&config, Duration::from_secs(1), Duration::from_secs(1)).is_err());
        }
    }
}
