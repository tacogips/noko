//! Materialize upstream millisecond watchdog settings into native policies.
use super::{AuthoredWorkflow, StallRecoveryPolicy};

fn seconds(value: &serde_json::Value) -> Option<u64> {
    value.as_u64().map(|ms| ms.div_ceil(1000).max(5))
}

pub(super) fn apply(source: &mut AuthoredWorkflow) {
    if let Some(supervision) = source
        .defaults
        .attributes
        .get("supervision")
        .and_then(|v| v.as_object())
    {
        let threshold = supervision.get("stallTimeoutMs").and_then(seconds);
        let interval = supervision.get("monitorIntervalMs").and_then(seconds);
        let mapped = StallRecoveryPolicy {
            enabled: Some(true),
            check_interval_seconds: interval.map(|v| threshold.map_or(v, |t| v.min(t))),
            stall_threshold_seconds: threshold,
            ..Default::default()
        };
        source.defaults.stall_recovery =
            crate::inherit::merge_stall(Some(mapped), source.defaults.stall_recovery.take());
    }
    if let Some(steps) = &mut source.steps {
        for step in steps {
            if let Some(threshold) = step.attributes.get("stallTimeoutMs").and_then(seconds) {
                let mapped = StallRecoveryPolicy {
                    enabled: Some(true),
                    stall_threshold_seconds: Some(threshold),
                    check_interval_seconds: Some(threshold.min(30)),
                    ..Default::default()
                };
                step.stall_recovery =
                    crate::inherit::merge_stall(Some(mapped), step.stall_recovery.take());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn maps_rounded_values_and_preserves_native_overrides() {
        let mut source: AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"w", "defaults":{"supervision":{"monitorIntervalMs":5100,"stallTimeoutMs":20100},"stallRecovery":{"stallThresholdSeconds":40}},"steps":[{"id":"s","nodeId":"n","stallTimeoutMs":6001,"stallRecovery":{"enabled":false}}]})).unwrap();
        apply(&mut source);
        let defaults = source.defaults.stall_recovery.unwrap();
        assert_eq!(defaults.check_interval_seconds, Some(6));
        assert_eq!(defaults.stall_threshold_seconds, Some(40));
        let step = source.steps.unwrap().remove(0).stall_recovery.unwrap();
        assert_eq!(step.stall_threshold_seconds, Some(7));
        assert_eq!(step.enabled, Some(false));
    }
}
