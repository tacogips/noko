//! Authored workflow decoding and field validation.

#[cfg(test)]
use super::{DefaultValidator, PluginCatalog, ValidationContext};
use super::{
    StallRecoveryPolicy, ValidationIssue, issue, validate_node, validate_raw_stall_policies,
    validate_settings,
};
use crate::model::validate_stall_policy_fields;
use serde_json::Value;

fn validate_trigger_defaults(
    defaults: &crate::model::TriggerDefaults,
    issues: &mut Vec<ValidationIssue>,
) {
    let mut settings = crate::overlap::OverlapSettings::default();
    for (key, value) in &defaults.settings {
        let path = format!("/triggerDefaults/{key}");
        match key.as_str() {
            "overlapPolicy" => match value.as_str() {
                Some(value) => settings.policy = Some(value.to_owned()),
                None => issues.push(issue(&path, "type", "expected overlap policy string")),
            },
            "maxQueuedRuns" => match value.as_i64().filter(|value| *value > 0) {
                Some(value) => settings.max_queued_runs = Some(value),
                None => issues.push(issue(&path, "type", "expected positive integer")),
            },
            "maxConcurrentRuns" => match value.as_i64().filter(|value| *value > 0) {
                Some(value) => settings.max_concurrent_runs = Some(value),
                None => issues.push(issue(&path, "type", "expected positive integer")),
            },
            _ => issues.push(issue(&path, "unknownKey", "unknown trigger default field")),
        }
    }
    if let Err(error) = crate::overlap::resolve_overlap(None, Some(&settings)) {
        issues.push(issue(
            "/triggerDefaults",
            "invalidOverlap",
            &error.to_string(),
        ));
    }
}

/// Validate the supported raw subset, rejecting unsupported keys and explicit nulls.
pub fn validate_raw_value(value: &Value) -> Result<(), Vec<ValidationIssue>> {
    let Some(root) = value.as_object() else {
        return Err(vec![issue("", "type", "workflow must be an object")]);
    };
    let mut issues = validate_raw_stall_policies(value).err().unwrap_or_default();
    fn strict_object(
        value: &Value,
        path: &str,
        allowed: &[&str],
        issues: &mut Vec<ValidationIssue>,
    ) {
        let Some(map) = value.as_object() else {
            issues.push(issue(path, "type", "expected object"));
            return;
        };
        for (key, value) in map {
            let path = format!("{path}/{key}");
            if !allowed.contains(&key.as_str()) {
                issues.push(issue(&path, "unsupported", "field is not yet supported"));
            } else if value.is_null() {
                issues.push(issue(&path, "type", "explicit null is not supported"));
            }
        }
    }
    strict_object(
        value,
        "",
        &[
            "id",
            "workflowId",
            "description",
            "requiredEnvironment",
            "extends",
            "defaults",
            "nodes",
            "nodeRegistry",
            "steps",
            "transitions",
            "memories",
            "loop",
            "handover",
            "triggerDefaults",
            "admission",
            "entryStepId",
            "managerStepId",
            "maxLoopIterations",
        ],
        &mut issues,
    );
    if let Some(defaults) = root.get("defaults") {
        strict_object(
            defaults,
            "/defaults",
            &[
                "stallRecovery",
                "sessionPolicy",
                "retry",
                "handover",
                "inputFilters",
                "memories",
                "backend",
                "placement",
                "timeoutMs",
            ],
            &mut issues,
        );
    }
    for (key, allowed) in [
        (
            "nodes",
            &[
                "id",
                "kind",
                "pluginId",
                "addonId",
                "plugin",
                "addon",
                "env",
                "version",
                "integrityDigest",
                "stallRecovery",
                "prompt",
                "command",
                "image",
                "jsonSchemaFrom",
                "args",
                "inputFilters",
                "memories",
                "locks",
                "timeoutMs",
                "durationSeconds",
                "sandbox",
                "container",
                "sessionPolicy",
                "retry",
                "handover",
                "jsonSchema",
                "outputSchema",
                "backend",
                "placement",
                "nativeStructuredOutput",
                "toolPolicy",
                "agentSandbox",
                "agentToolPolicy",
                "config",
                "inputs",
            ][..],
        ),
        (
            "nodeRegistry",
            &[
                "nodeFile",
                "nodeRef",
                "execution",
                "repeat",
                "requiredEnvironment",
                "id",
                "kind",
                "pluginId",
                "addonId",
                "plugin",
                "addon",
                "env",
                "version",
                "integrityDigest",
                "stallRecovery",
                "prompt",
                "command",
                "image",
                "jsonSchemaFrom",
                "args",
                "inputFilters",
                "memories",
                "locks",
                "timeoutMs",
                "durationSeconds",
                "sandbox",
                "container",
                "sessionPolicy",
                "retry",
                "handover",
                "jsonSchema",
                "outputSchema",
                "backend",
                "placement",
                "nativeStructuredOutput",
                "toolPolicy",
                "agentSandbox",
                "agentToolPolicy",
                "config",
                "inputs",
            ][..],
        ),
        (
            "memories",
            &[
                "id",
                "description",
                "purpose",
                "dataSchema",
                "scope",
                "defaultLimit",
                "historyRetention",
            ][..],
        ),
        (
            "steps",
            &[
                "id",
                "nodeId",
                "stallRecovery",
                "transitions",
                "sessionPolicy",
                "retry",
                "handover",
                "inputFilters",
                "memories",
                "backend",
                "placement",
                "timeoutMs",
            ][..],
        ),
    ] {
        if let Some(values) = root.get(key) {
            if let Some(values) = values.as_array() {
                for (index, value) in values.iter().enumerate() {
                    strict_object(value, &format!("/{key}/{index}"), allowed, &mut issues);
                    if key == "nodeRegistry" {
                        for (nested, fields) in [
                            ("nodeRef", &["workflowId", "nodeId"][..]),
                            ("execution", &["mode", "decisionBy"][..]),
                            ("repeat", &["while", "restartAt", "maxIterations"][..]),
                        ] {
                            if let Some(value) = value.get(nested) {
                                strict_object(
                                    value,
                                    &format!("/{key}/{index}/{nested}"),
                                    fields,
                                    &mut issues,
                                );
                            }
                        }
                    }
                    if matches!(key, "nodes" | "nodeRegistry") {
                        for nested in ["plugin", "addon"] {
                            if let Some(plugin) = value.get(nested) {
                                strict_object(
                                    plugin,
                                    &format!("/{key}/{index}/{nested}"),
                                    &[
                                        "name",
                                        "pluginId",
                                        "addonId",
                                        "version",
                                        "integrityDigest",
                                        "config",
                                        "inputs",
                                        "env",
                                        "container",
                                        "sandbox",
                                    ],
                                    &mut issues,
                                );
                            }
                        }
                    }
                }
            } else {
                issues.push(issue(&format!("/{key}"), "type", "expected array"));
            }
        }
    }
    for key in ["loop", "handover", "triggerDefaults", "admission"] {
        if let Some(value) = root.get(key)
            && !value.is_object()
        {
            issues.push(issue(&format!("/{key}"), "type", "expected object"));
        }
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

/// Validate local stall fields on a typed authored workflow.
pub fn validate_authored_typed(
    workflow: &crate::model::AuthoredWorkflow,
) -> Result<(), Vec<ValidationIssue>> {
    let mut issues = Vec::new();
    if let Some(admission) = &workflow.admission {
        let name = &admission.directory_environment;
        let valid_name = name
            .bytes()
            .next()
            .is_some_and(|first| first.is_ascii_alphabetic() || first == b'_')
            && name
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_');
        if !valid_name
            || !(1..=64).contains(&admission.capacity)
            || admission.weight == 0
            || admission.weight > admission.capacity
            || !(1..=3600).contains(&admission.wait_timeout_seconds)
            || admission.minimum_remaining_seconds > 3600
        {
            issues.push(issue(
                "/admission",
                "invalidAdmission",
                "invalid admission capacity or timing policy",
            ));
        }
    }
    for (index, name) in workflow.required_environment.iter().enumerate() {
        let valid = name
            .bytes()
            .next()
            .is_some_and(|first| first.is_ascii_alphabetic() || first == b'_')
            && name
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_');
        if !valid {
            issues.push(issue(
                &format!("/requiredEnvironment/{index}"),
                "invalidField",
                "invalid environment variable name",
            ));
        }
    }
    validate_trigger_defaults(&workflow.trigger_defaults, &mut issues);
    let mut check = |policy: Option<&StallRecoveryPolicy>, path: String| {
        if let Some(policy) = policy
            && let Err(error) = validate_stall_policy_fields(policy)
        {
            issues.push(issue(&path, "invalidField", &error.to_string()));
        }
    };
    check(
        workflow.defaults.stall_recovery.as_ref(),
        "/defaults/stallRecovery".into(),
    );
    for (i, node) in workflow.nodes.iter().enumerate() {
        check(
            node.stall_recovery.as_ref(),
            format!("/nodes/{i}/stallRecovery"),
        );
    }
    for (i, node) in workflow.node_registry.iter().enumerate() {
        check(
            node.stall_recovery.as_ref(),
            format!("/nodeRegistry/{i}/stallRecovery"),
        );
    }
    if let Some(steps) = &workflow.steps {
        for (i, step) in steps.iter().enumerate() {
            check(
                step.stall_recovery.as_ref(),
                format!("/steps/{i}/stallRecovery"),
            );
        }
    }
    for (i, node) in workflow.nodes.iter().enumerate() {
        if matches!(node.kind, crate::model::NodeKind::Registry(_)) {
            issues.push(issue(
                &format!("/nodes/{i}/kind"),
                "missingKind",
                "authored nodes require an executable kind",
            ));
        }
        validate_node(&node.kind, &format!("/nodes/{i}"), &mut issues);
    }
    for (i, node) in workflow.node_registry.iter().enumerate() {
        validate_node(&node.kind, &format!("/nodeRegistry/{i}"), &mut issues);
    }
    for (i, memory) in workflow.memories.iter().enumerate() {
        if memory.id.trim().is_empty() {
            issues.push(issue(
                &format!("/memories/{i}/id"),
                "invalidField",
                "memory id must not be blank",
            ));
        }
    }
    if let Some(metadata) = &workflow.loop_metadata
        && (metadata.convergence.max_gate_visits == 0
            || metadata.convergence.max_repeated_finding_rounds == 0)
    {
        issues.push(issue(
            "/loop/convergence",
            "invalidField",
            "convergence caps must be positive",
        ));
    }
    validate_settings(&workflow.defaults.attributes, "/defaults", &mut issues);
    if let Some(steps) = &workflow.steps {
        for (i, step) in steps.iter().enumerate() {
            validate_settings(&step.attributes, &format!("/steps/{i}"), &mut issues);
        }
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

fn decode_typed(value: Value) -> Result<crate::model::AuthoredWorkflow, Vec<ValidationIssue>> {
    validate_raw_value(&value)?;
    let workflow = serde_json::from_value(value)
        .map_err(|error| vec![issue("", "type", &error.to_string())])?;
    validate_authored_typed(&workflow)?;
    Ok(workflow)
}

/// Decode and validate the currently supported JSON authored subset.
pub fn validate_authored_bytes(
    bytes: &[u8],
) -> Result<crate::model::AuthoredWorkflow, Vec<ValidationIssue>> {
    let value = crate::decode::decode_authored_json(bytes)
        .map_err(|error| vec![issue("", "decode", &error.to_string())])?;
    decode_typed(value)
}

/// Decode and validate the currently supported TOML authored subset.
pub fn validate_authored_toml(
    input: &str,
) -> Result<crate::model::AuthoredWorkflow, Vec<ValidationIssue>> {
    let value = crate::decode::decode_authored_toml(input)
        .map_err(|error| vec![issue("", "decode", &error.to_string())])?;
    decode_typed(value)
}

/// Decode and validate the currently supported YAML authored subset.
pub fn validate_authored_yaml(
    input: &str,
) -> Result<crate::model::AuthoredWorkflow, Vec<ValidationIssue>> {
    let value = crate::decode::decode_authored_yaml(input)
        .map_err(|error| vec![issue(&error.path, "decode", &error.to_string())])?;
    decode_typed(value)
}

#[cfg(test)]
mod authored_boundary_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn validates_admission_limits_and_defaults() {
        let input = json!({"id":"a", "nodes":[{"id":"n","kind":"agent"}], "admission":{"directoryEnvironment":"POOL_DIR", "capacity":4}});
        let bytes = serde_json::to_vec(&input).unwrap();
        let authored = validate_authored_bytes(&bytes).unwrap();
        let admission = authored.admission.as_ref().unwrap();
        assert_eq!((admission.weight, admission.wait_timeout_seconds), (1, 600));
        let definition = crate::model::WorkflowDefinition::materialize(authored).unwrap();
        let catalog = PluginCatalog::default();
        assert!(
            DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[]
                    }
                )
                .is_ok()
        );
        for admission in [
            json!({"directoryEnvironment":"BAD-NAME","capacity":1}),
            json!({"directoryEnvironment":"POOL","capacity":0}),
            json!({"directoryEnvironment":"POOL","capacity":2,"weight":3}),
            json!({"directoryEnvironment":"POOL","capacity":2,"waitTimeoutSeconds":3601}),
        ] {
            let bytes = serde_json::to_vec(&json!({"id":"a","admission":admission})).unwrap();
            assert!(validate_authored_bytes(&bytes).is_err());
        }
    }
    #[test]
    fn validates_required_environment_names() {
        assert!(
            validate_authored_bytes(br#"{"id":"a","requiredEnvironment":["TOKEN_NAME"]}"#).is_ok()
        );
        assert!(
            validate_authored_bytes(br#"{"id":"a","requiredEnvironment":["BAD-NAME"]}"#).is_err()
        );
    }
    #[test]
    fn validates_trigger_overlap_defaults() {
        assert!(validate_authored_bytes(br#"{"id":"a","triggerDefaults":{"overlapPolicy":"queue","maxQueuedRuns":2},"nodes":[{"id":"n","kind":"agent"}]}"#).is_ok());
        assert!(
            validate_authored_bytes(br#"{"id":"a","triggerDefaults":{"overlapPolicy":"bad"}}"#)
                .is_err()
        );
        assert!(
            validate_authored_bytes(br#"{"id":"a","triggerDefaults":{"maxQueuedRuns":0}}"#)
                .is_err()
        );
        assert!(
            validate_authored_bytes(br#"{"id":"a","triggerDefaults":{"maxQueuedRuns":2.0}}"#)
                .is_err()
        );
    }
    #[test]
    fn registry_backed_steps_and_typed_metadata() {
        let input = br#"{"id":"a","defaults":{"stallRecovery":{"checkIntervalSeconds":60}},"nodeRegistry":[{"id":"n","kind":"agent","stallRecovery":{"stallThresholdSeconds":120}}],"steps":[{"id":"s","nodeId":"n"}],"memories":[{"id":"memory-a","description":"context"}],"loop":{"convergence":{"enabled":false}}}"#;
        let source = validate_authored_bytes(input).unwrap();
        assert_eq!(source.memories[0].id, "memory-a");
        let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
        let catalog = PluginCatalog::default();
        assert!(
            DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[]
                    }
                )
                .is_ok()
        );
    }
    #[test]
    fn strict_boundary_and_inheritance() {
        assert!(validate_authored_bytes(br#"{"id":"a","id":"b"}"#).is_err());
        assert!(validate_authored_bytes(br#"{"id":"a","steps":null}"#).is_err());
        assert!(
            validate_authored_bytes(
                br#"{"id":"a","nodes":[{"id":"x","kind":"agent","unknown":1}]}"#
            )
            .is_err()
        );
        assert!(validate_authored_bytes(br#"{"id":"a","defaults":{"stallRecovery":{"checkIntervalSeconds":240}},"nodes":[{"id":"x","kind":"agent","stallRecovery":{"stallThresholdSeconds":300}}]}"#).is_ok());
        assert!(
            validate_authored_yaml("id: a\ndefaults:\n  stallRecovery:\n    enabled: yes\n")
                .is_err()
        );
    }
    #[test]
    fn validates_supported_step_and_default_settings() {
        let valid = br#"{"id":"a","defaults":{"sessionPolicy":{"mode":"new"},"retry":{"maxAttempts":2}},"nodes":[{"id":"n","kind":"agent","prompt":"work"}],"steps":[{"id":"s","nodeId":"n","timeoutMs":1000}] }"#;
        let authored = validate_authored_bytes(valid).unwrap();
        let definition = crate::model::WorkflowDefinition::materialize(authored).unwrap();
        let catalog = PluginCatalog::default();
        assert!(
            DefaultValidator
                .validate(
                    definition,
                    &ValidationContext {
                        catalog: &catalog,
                        actions: &[]
                    }
                )
                .is_ok()
        );
        let bad = br#"{"id":"a","defaults":{"retry":{"maxAttempts":2.0}},"nodes":[{"id":"n","kind":"agent"}]}"#;
        assert!(validate_authored_bytes(bad).is_err());
        let bad_session = br#"{"id":"a","defaults":{"sessionPolicy":{"unexpected":true}},"nodes":[{"id":"n","kind":"agent"}]}"#;
        assert!(validate_authored_bytes(bad_session).is_err());
    }
    #[test]
    fn session_policy_is_checked_after_step_override() {
        let make = |step: Value| {
            let source = serde_json::from_value(json!({"id":"a", "defaults":{"sessionPolicy":{"mode":"reuse"}}, "nodes":[{"id":"n","kind":"agent","nativeStructuredOutput":true,"jsonSchema":{"type":"object"}}], "steps":[step]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            DefaultValidator
                .validate(make(json!({"id":"s","nodeId":"n"})), &context)
                .is_err()
        );
        assert!(
            DefaultValidator
                .validate(
                    make(json!({"id":"s","nodeId":"n","sessionPolicy":{"mode":"new"}})),
                    &context
                )
                .is_ok()
        );
    }
}
