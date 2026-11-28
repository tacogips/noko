//! Structural and field-local workflow validation.

use crate::model::{StallRecoveryPolicy, validate_stall_policy_fields};
pub use crate::plugin::{
    AuthorizedPluginTarget, PluginCatalog, ResolvedPluginAction, ValidationContext,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

mod authored;
mod node_validation;
mod payload_fields;
mod payload_semantics;
mod schema;
mod template_dependencies;
pub use authored::{
    validate_authored_bytes, validate_authored_toml, validate_authored_typed,
    validate_authored_yaml, validate_raw_value,
};
use node_validation::{
    node_attributes, schema_sources, validate_node, validate_payload_output, validate_settings,
};
pub use schema::validate_output_schema;

/// A validation issue associated with an input path.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ValidationIssue {
    pub path: String,
    pub code: String,
    pub message: String,
}

fn issue(path: &str, code: &str, message: &str) -> ValidationIssue {
    ValidationIssue {
        path: path.into(),
        code: code.into(),
        message: message.into(),
    }
}

/// Reject mutually exclusive fresh, resume and rerun entry requests.
pub fn validate_entry_modes(fresh: bool, resume: bool, rerun: bool) -> Result<(), ValidationIssue> {
    if u8::from(fresh) + u8::from(resume) + u8::from(rerun) > 1 {
        return Err(issue(
            "/entryMode",
            "conflictingEntryModes",
            "fresh, resume and rerun are mutually exclusive",
        ));
    }
    Ok(())
}

fn find_node<'a>(
    source: &'a crate::model::AuthoredWorkflow,
    id: &crate::model::NodeId,
) -> Option<&'a crate::model::NodeRef> {
    source
        .nodes
        .iter()
        .find(|node| &node.id == id)
        .or_else(|| source.node_registry.iter().find(|node| &node.id == id))
}

fn node_stall(
    source: &crate::model::AuthoredWorkflow,
    node: &crate::model::NodeRef,
) -> Option<StallRecoveryPolicy> {
    let registry = source
        .node_registry
        .iter()
        .find(|item| item.id == node.id)
        .and_then(|item| item.stall_recovery.clone());
    crate::inherit::merge_stall(registry, node.stall_recovery.clone())
}

fn validate_stall(value: &Value, path: &str, issues: &mut Vec<ValidationIssue>) {
    let Some(fields) = value.as_object() else {
        issues.push(issue(path, "type", "stall recovery must be an object"));
        return;
    };
    let mut has_raw_issue = false;
    for (key, value) in fields {
        let field_path = format!("{path}/{key}");
        let valid = match key.as_str() {
            "enabled" => value.is_boolean(),
            "checkIntervalSeconds"
            | "stallThresholdSeconds"
            | "nudgeGraceSeconds"
            | "maxNudges"
            | "maxHandoverRestarts" => value.as_u64().is_some(),
            "strategy" | "nudgePrompt" | "handoverPromptTemplate" => value.is_string(),
            _ => {
                issues.push(issue(
                    &field_path,
                    "unknownKey",
                    "unknown stall recovery field",
                ));
                has_raw_issue = true;
                continue;
            }
        };
        if !valid {
            issues.push(issue(
                &field_path,
                "type",
                "invalid stall recovery field type",
            ));
            has_raw_issue = true;
        }
    }
    if !has_raw_issue {
        match serde_json::from_value::<StallRecoveryPolicy>(value.clone()) {
            Ok(policy) => {
                if let Err(error) = validate_stall_policy_fields(&policy) {
                    issues.push(issue(path, "invalidField", &error.to_string()));
                }
            }
            Err(error) => issues.push(issue(path, "invalidField", &error.to_string())),
        }
    }
}

fn visit_policy(value: &Value, path: &str, issues: &mut Vec<ValidationIssue>) {
    if let Some(policy) = value.get("stallRecovery") {
        validate_stall(policy, &format!("{path}/stallRecovery"), issues);
    }
}

/// Check stall-recovery structural and field-local constraints on a decoded value.
/// Additional workflow structural and semantic validation is required before dispatch.
pub fn validate_raw_stall_policies(value: &Value) -> Result<(), Vec<ValidationIssue>> {
    let mut issues = Vec::new();
    if let Some(defaults) = value.get("defaults") {
        visit_policy(defaults, "/defaults", &mut issues);
    }
    for key in ["nodes", "nodeRegistry", "steps"] {
        if let Some(items) = value.get(key).and_then(Value::as_array) {
            for (index, item) in items.iter().enumerate() {
                visit_policy(item, &format!("/{key}/{index}"), &mut issues);
            }
        }
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

/// Validate per-step resolved stall policies and node references after materialization.
/// Other semantic and trusted-plugin checks are required before dispatch.
pub fn validate_materialized_stall_policies(
    definition: &crate::model::WorkflowDefinition,
) -> Result<(), Vec<ValidationIssue>> {
    use crate::model::{resolve_stall_recovery, validate_resolved_stall_policy};
    let source = definition.authored();
    let mut issues = Vec::new();
    let mut check_fields = |policy: Option<&StallRecoveryPolicy>, path: String| {
        if let Some(policy) = policy
            && let Err(error) = validate_stall_policy_fields(policy)
        {
            issues.push(issue(&path, "invalidField", &error.to_string()));
        }
    };
    check_fields(
        source.defaults.stall_recovery.as_ref(),
        "/defaults/stallRecovery".into(),
    );
    for (index, node) in source.nodes.iter().enumerate() {
        check_fields(
            node.stall_recovery.as_ref(),
            format!("/nodes/{index}/stallRecovery"),
        );
    }
    for (index, step) in definition.steps().iter().enumerate() {
        check_fields(
            step.stall_recovery.as_ref(),
            format!("/steps/{index}/stallRecovery"),
        );
    }
    let mut node_counts = std::collections::BTreeMap::new();
    for node in &source.nodes {
        *node_counts.entry(&node.id).or_insert(0_usize) += 1;
    }
    let mut registry_counts = std::collections::BTreeMap::new();
    for node in &source.node_registry {
        *registry_counts.entry(&node.id).or_insert(0_usize) += 1;
    }
    let mut step_counts = std::collections::BTreeMap::new();
    for step in definition.steps() {
        *step_counts.entry(&step.id).or_insert(0_usize) += 1;
    }
    for (index, node) in source.nodes.iter().enumerate() {
        if node_counts[&node.id] > 1 {
            issues.push(issue(
                &format!("/nodes/{index}/id"),
                "duplicate",
                "duplicate node id",
            ));
        }
    }
    for (index, node) in source.node_registry.iter().enumerate() {
        if registry_counts[&node.id] > 1 {
            issues.push(issue(
                &format!("/nodeRegistry/{index}/id"),
                "duplicate",
                "duplicate registry node id",
            ));
        }
    }
    for (index, transition) in definition.transitions().iter().enumerate() {
        let mut check = |step: &crate::model::StepId, field: &str| {
            if !step_counts.contains_key(step) {
                issues.push(issue(
                    &format!("/transitions/{index}/{field}"),
                    "missingReference",
                    "step does not exist",
                ));
            }
        };
        check(&transition.from_step_id, "fromStepId");
        match &transition.target {
            crate::model::TransitionTarget::Local { to_step_id, .. } => {
                check(to_step_id, "toStepId")
            }
            crate::model::TransitionTarget::CrossWorkflow { resume_step_id, .. }
            | crate::model::TransitionTarget::DynamicWorkflow { resume_step_id, .. } => {
                if let Some(step) = resume_step_id {
                    check(step, "resumeStepId");
                }
            }
            crate::model::TransitionTarget::Fanout {
                target_step_id,
                join_step_id,
                external_workflow_id,
                ..
            } => {
                check(join_step_id, "joinStepId");
                if external_workflow_id.is_none() {
                    check(target_step_id, "targetStepId");
                }
            }
        }
    }
    for (index, step) in definition.steps().iter().enumerate() {
        if step_counts[&step.id] > 1 {
            issues.push(issue(
                &format!("/steps/{index}/id"),
                "duplicate",
                "duplicate step id",
            ));
        }
        let Some(node) = find_node(source, &step.node_id) else {
            issues.push(issue(
                &format!("/steps/{index}/nodeId"),
                "missingReference",
                "node does not exist",
            ));
            continue;
        };
        let node_policy = node_stall(source, node);
        let resolved = resolve_stall_recovery(
            source.defaults.stall_recovery.as_ref(),
            node_policy.as_ref(),
            step.stall_recovery.as_ref(),
            None,
        );
        if let Err(error) = validate_resolved_stall_policy(&resolved) {
            issues.push(issue(
                &format!("/steps/{index}/stallRecovery"),
                "invalidPolicy",
                &error.to_string(),
            ));
        }
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

/// Validate request overrides against every materialized step before execution.
pub fn validate_request_stall_override(
    definition: &crate::model::WorkflowDefinition,
    request: &StallRecoveryPolicy,
) -> Result<(), Vec<ValidationIssue>> {
    use crate::model::{resolve_stall_recovery, validate_resolved_stall_policy};
    let mut issues = Vec::new();
    if let Err(error) = validate_stall_policy_fields(request) {
        issues.push(issue("/stallRecovery", "invalidField", &error.to_string()));
    }
    let source = definition.authored();
    for (index, step) in definition.steps().iter().enumerate() {
        let Some(node) = find_node(source, &step.node_id) else {
            issues.push(issue(
                &format!("/steps/{index}/nodeId"),
                "missingReference",
                "node does not exist",
            ));
            continue;
        };
        let node_policy = node_stall(source, node);
        let resolved = resolve_stall_recovery(
            source.defaults.stall_recovery.as_ref(),
            node_policy.as_ref(),
            step.stall_recovery.as_ref(),
            Some(request),
        );
        if let Err(error) = validate_resolved_stall_policy(&resolved) {
            issues.push(issue(
                &format!("/steps/{index}/stallRecovery"),
                "invalidPolicy",
                &error.to_string(),
            ));
        }
    }
    if issues.is_empty() {
        Ok(())
    } else {
        Err(issues)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn missing_local_transition_target_is_rejected() {
        let authored = serde_json::from_value(json!({
            "id": "demo", "nodes": [{"id": "n1", "kind": "agent"}],
            "transitions": [{"fromStepId": "n1", "target": {"kind": "local", "toStepId": "missing"}}]
        })).unwrap();
        let definition = crate::model::WorkflowDefinition::materialize(authored).unwrap();
        let issues = validate_materialized_stall_policies(&definition).unwrap_err();
        assert!(
            issues
                .iter()
                .any(|issue| issue.path == "/transitions/0/toStepId")
        );
    }
    #[test]
    fn materialized_threshold_checked_after_inheritance() {
        let make = |node_policy: Value| {
            let authored = serde_json::from_value(json!({
                "id": "demo", "defaults": {"stallRecovery": {"enabled": false, "checkIntervalSeconds": 240}},
                "nodes": [{"id": "n1", "kind": "agent", "stallRecovery": node_policy}]
            })).unwrap();
            crate::model::WorkflowDefinition::materialize(authored).unwrap()
        };
        assert!(
            validate_materialized_stall_policies(&make(json!({"stallThresholdSeconds": 300})))
                .is_ok()
        );
        assert!(validate_materialized_stall_policies(&make(json!({}))).is_err());
        let request = StallRecoveryPolicy {
            enabled: Some(false),
            check_interval_seconds: Some(400),
            ..Default::default()
        };
        assert!(
            validate_request_stall_override(&make(json!({"stallThresholdSeconds": 300})), &request)
                .is_err()
        );
    }
    #[test]
    fn strict_types_and_local_only_validation() {
        assert!(validate_raw_stall_policies(&json!({"defaults": {"stallRecovery": {"enabled": false, "checkIntervalSeconds": 240, "stallThresholdSeconds": 180}}})).is_ok());
        for value in [
            json!(null),
            json!({"enabled": "yes"}),
            json!({"checkIntervalSeconds": 30.0}),
            json!({"unexpected": true}),
        ] {
            assert!(
                validate_raw_stall_policies(&json!({"defaults": {"stallRecovery": value}}))
                    .is_err()
            );
        }
        assert!(
            validate_raw_stall_policies(&json!({"payload": {"stallRecovery": "user data"}}))
                .is_ok()
        );
    }
}

/// A materialized step paired with its exact authorized plugin identity, when applicable.
#[derive(Debug, Clone, PartialEq)]
pub struct ValidatedStep {
    pub step: crate::model::StepRef,
    pub plugin_target: Option<AuthorizedPluginTarget>,
}

/// A workflow whose supported subset passed validation.
#[derive(Debug, Clone, PartialEq)]
pub struct ValidatedWorkflow {
    pub definition: crate::model::WorkflowDefinition,
    pub steps: Vec<ValidatedStep>,
    /// Runtime child session step budget, present for dynamic workflows.
    pub dynamic_child_step_budget: Option<u64>,
}

/// Caller-supplied per-node payloads.
pub type NodePayloads = std::collections::BTreeMap<crate::model::NodeId, Value>;

/// Fail-closed validator for the currently supported workflow subset.
#[derive(Debug, Clone, Copy, Default)]
pub struct DefaultValidator;

impl DefaultValidator {
    /// Validate the supported workflow subset and bind plugins to trusted identities.
    pub fn validate(
        &self,
        definition: crate::model::WorkflowDefinition,
        context: &ValidationContext<'_>,
    ) -> Result<ValidatedWorkflow, Vec<ValidationIssue>> {
        self.validate_with_payloads(definition, &NodePayloads::new(), context)
    }

    /// Validate with caller payloads, rejecting unsupported payload fields.
    pub fn validate_with_payloads(
        &self,
        definition: crate::model::WorkflowDefinition,
        payloads: &NodePayloads,
        context: &ValidationContext<'_>,
    ) -> Result<ValidatedWorkflow, Vec<ValidationIssue>> {
        let mut issues = validate_materialized_stall_policies(&definition)
            .err()
            .unwrap_or_default();
        let source = definition.authored();
        issues.extend(validate_authored_typed(source).err().unwrap_or_default());
        for (id, payload) in payloads {
            let path = format!("/payloads/{id}");
            if find_node(source, id).is_none() {
                issues.push(issue(&path, "missingReference", "node does not exist"));
            }
            let Some(fields) = payload.as_object() else {
                issues.push(issue(&path, "type", "node payload must be an object"));
                continue;
            };
            if fields
                .get("id")
                .is_some_and(|value| value.as_str() != Some(id.as_str()))
            {
                issues.push(issue(
                    &format!("{path}/id"),
                    "mismatchedId",
                    "payload id does not match its node",
                ));
            }
            for (key, value) in fields {
                let Some(valid) = payload_fields::valid(key, value) else {
                    issues.push(issue(
                        &format!("{path}/{key}"),
                        "unsupported",
                        "payload field is not yet supported",
                    ));
                    continue;
                };
                if !valid {
                    issues.push(issue(
                        &format!("{path}/{key}"),
                        "type",
                        "invalid payload field type",
                    ));
                }
            }
            payload_semantics::validate(fields, &path, &mut issues);
            if let Some(policy) = fields.get("backendPolicy")
                && let Ok(policy) =
                    serde_json::from_value::<crate::model::BackendPolicy>(policy.clone())
                && !policy.valid(
                    fields.contains_key("executionBackend"),
                    fields.get("model").and_then(Value::as_str),
                )
            {
                issues.push(issue(
                    &format!("{path}/backendPolicy"),
                    "invalidBackendPolicy",
                    "backend selection policy is inconsistent",
                ));
            }
            if let Some(output) = fields.get("output") {
                validate_payload_output(output, &format!("{path}/output"), &mut issues);
                if output
                    .get("nativeStructuredOutput")
                    .and_then(Value::as_bool)
                    == Some(true)
                    && fields.get("executionBackend").and_then(Value::as_str) != Some("codex-agent")
                {
                    issues.push(issue(
                        &format!("{path}/output/nativeStructuredOutput"),
                        "invalidBackend",
                        "native structured output requires a codex-agent backend",
                    ));
                }
            }
            if let Some(policy) = fields.get("sessionPolicy") {
                validate_settings(
                    &serde_json::Map::from_iter([("sessionPolicy".into(), policy.clone())]),
                    &path,
                    &mut issues,
                );
            }
        }
        if definition.steps().is_empty() {
            issues.push(issue("/steps", "empty", "workflow has no steps"));
        }
        if source.extends.is_some() {
            issues.push(issue(
                "/extends",
                "unresolved",
                "workflow inheritance must be resolved before validation",
            ));
        }
        validate_settings(&source.defaults.attributes, "/defaults", &mut issues);
        for (index, node) in source.nodes.iter().enumerate() {
            validate_node(&node.kind, &format!("/nodes/{index}"), &mut issues);
        }
        for (key, value) in &source.attributes {
            if matches!(key.as_str(), "entryStepId" | "managerStepId") {
                let exists = value
                    .as_str()
                    .is_some_and(|id| definition.steps().iter().any(|step| step.id.as_str() == id));
                if !exists {
                    issues.push(issue(
                        &format!("/{key}"),
                        "missingReference",
                        "step does not exist",
                    ));
                }
            } else if key == "maxLoopIterations" {
                if value.as_u64().is_none() {
                    issues.push(issue(
                        &format!("/{key}"),
                        "type",
                        "expected unsigned integer",
                    ));
                }
            } else {
                issues.push(issue(
                    &format!("/{key}"),
                    "unsupported",
                    "workflow field is not yet supported",
                ));
            }
        }
        for (index, transition) in definition.transitions().iter().enumerate() {
            let (condition, label) = match &transition.target {
                crate::model::TransitionTarget::Local {
                    condition, label, ..
                }
                | crate::model::TransitionTarget::CrossWorkflow {
                    condition, label, ..
                } => (condition, label),
                crate::model::TransitionTarget::DynamicWorkflow {
                    condition,
                    label,
                    policy,
                    ..
                } => {
                    if let Err(error) = crate::dynamic::validate_policy(policy) {
                        issues.push(issue(
                            &format!("/transitions/{index}/policy"),
                            "invalidPolicy",
                            &error.to_string(),
                        ));
                    }
                    (condition, label)
                }
                crate::model::TransitionTarget::Fanout {
                    condition,
                    label,
                    fanout_decl,
                    ..
                } => {
                    if let Err(error) = crate::fanout::validate_declaration(fanout_decl) {
                        issues.push(issue(
                            &format!("/transitions/{index}/fanoutDecl"),
                            "invalidFanout",
                            &error.to_string(),
                        ));
                    }
                    (condition, label)
                }
            };
            if let Some(condition) = condition
                && let Err(error) = crate::expr::validate_expression(condition)
            {
                issues.push(issue(
                    &format!("/transitions/{index}/condition"),
                    "invalidExpression",
                    &error.to_string(),
                ));
            }
            if !crate::model::is_unconditional_label(label.as_ref())
                && let Some(step) = definition
                    .steps()
                    .iter()
                    .find(|step| step.id == transition.from_step_id)
                && let Some(node) = find_node(source, &step.node_id)
                && (matches!(&node.kind, crate::model::NodeKind::Agent(_))
                    || payloads.get(&node.id).is_some_and(|payload| {
                        payload.get("nodeType").and_then(Value::as_str) == Some("agent")
                            || payload.get("executionBackend").is_some()
                    }))
            {
                let (schema, from) = schema_sources(&node.kind, payloads.get(&node.id));
                if schema.is_none() && from.is_none() {
                    issues.push(issue(
                        &format!("/payloads/{}/output/jsonSchema", node.id),
                        "missingSchema",
                        "agent node driving a conditional label must declare an output schema",
                    ));
                }
            }
        }
        let mut steps = Vec::new();
        for (index, step) in definition.steps().iter().enumerate() {
            validate_settings(&step.attributes, &format!("/steps/{index}"), &mut issues);
            let Some(node) = find_node(source, &step.node_id) else {
                continue;
            };
            let attrs = node_attributes(&node.kind);
            let payload = payloads.get(&node.id);
            if matches!(&node.kind, crate::model::NodeKind::Registry(reference) if reference.plugin.is_none())
                && !payload_semantics::resolved_registry_payload(payload)
            {
                issues.push(issue(
                    &format!("/payloads/{}", node.id),
                    "missingPayload",
                    "registry node requires a resolved, non-plugin payload",
                ));
                continue;
            }
            let effective = |key: &str| {
                step.attributes
                    .get(key)
                    .or_else(|| payload.and_then(|payload| payload.get(key)))
                    .or_else(|| attrs.get(key))
                    .or_else(|| source.defaults.attributes.get(key))
            };
            let payload_projection = payload
                .and_then(|payload| payload.pointer("/output/projection"))
                .is_some();
            if matches!(node.kind, crate::model::NodeKind::Projection(_)) || payload_projection {
                let remote = effective("placement")
                    .is_some_and(|value| value.as_str() == Some("remote") || value.is_object());
                if remote {
                    issues.push(issue(
                        &format!("/steps/{index}/placement"),
                        "incompatiblePlacement",
                        "projection cannot use remote placement",
                    ));
                }
            }
            let reuse = effective("sessionPolicy")
                .is_some_and(|value| value.get("mode").and_then(Value::as_str) == Some("reuse"));
            if let Some(inherited) = effective("sessionPolicy")
                .and_then(|value| value.get("inheritFromStepId"))
                .and_then(Value::as_str)
                && !definition
                    .steps()
                    .iter()
                    .any(|step| step.id.as_str() == inherited.trim())
            {
                issues.push(issue(
                    &format!("/steps/{index}/sessionPolicy/inheritFromStepId"),
                    "missingReference",
                    "inherited session step does not exist",
                ));
            }
            let native = attrs.get("nativeStructuredOutput").and_then(Value::as_bool) == Some(true)
                || payload
                    .and_then(|payload| payload.pointer("/output/nativeStructuredOutput"))
                    .and_then(Value::as_bool)
                    == Some(true);
            if reuse && native {
                issues.push(issue(
                    &format!("/steps/{index}/sessionPolicy"),
                    "incompatibleSessionPolicy",
                    "native structured output cannot use session reuse",
                ));
            }
            let target = match crate::plugin::bind_node_plugin(&node.kind, context) {
                Ok(target) => target,
                Err(error) => {
                    issues.push(issue(
                        &format!("/steps/{index}"),
                        "pluginBinding",
                        &error.to_string(),
                    ));
                    None
                }
            };
            steps.push(ValidatedStep {
                step: step.clone(),
                plugin_target: target,
            });
        }
        template_dependencies::validate_template_dependencies(&definition, payloads, &mut issues);
        if issues.is_empty() {
            Ok(ValidatedWorkflow {
                definition,
                steps,
                dynamic_child_step_budget: None,
            })
        } else {
            Err(issues)
        }
    }
}

#[cfg(test)]
mod validator_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn session_inheritance_requires_reuse_and_known_step() {
        let make = |policy| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"s","nodeId":"n","sessionPolicy":policy}]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            DefaultValidator
                .validate(
                    make(json!({"mode":"reuse","inheritFromStepId":"s"})),
                    &context
                )
                .is_ok()
        );
        assert!(
            DefaultValidator
                .validate(
                    make(json!({"mode":"reuse","inheritFromStepId":"missing"})),
                    &context
                )
                .is_err()
        );
        assert!(
            DefaultValidator
                .validate(
                    make(json!({"mode":"new","inheritFromStepId":"s"})),
                    &context
                )
                .is_err()
        );
    }
    #[test]
    fn agent_conditional_label_requires_declared_payload_schema() {
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
        let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
        let node = crate::model::NodeId::new("n").unwrap();
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            DefaultValidator
                .validate(definition.clone(), &context)
                .is_err()
        );
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent", "jsonSchema":{"type":"object"}}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
        assert!(
            DefaultValidator
                .validate(
                    crate::model::WorkflowDefinition::materialize(source).unwrap(),
                    &context
                )
                .is_ok()
        );
        let invalid = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent", "jsonSchemaFrom":"not-a-pointer"}], "transitions":[{"fromStepId":"n", "target":{"kind":"local", "toStepId":"n", "label":"ready"}}]})).unwrap();
        assert!(
            DefaultValidator
                .validate(
                    crate::model::WorkflowDefinition::materialize(invalid).unwrap(),
                    &context
                )
                .is_err()
        );
        let payload = |output| NodePayloads::from([(node.clone(), json!({"output":output}))]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition.clone(), &payload(json!({})), &context)
                .is_err()
        );
        assert!(
            DefaultValidator
                .validate_with_payloads(
                    definition.clone(),
                    &payload(json!({"jsonSchema":{"type":"object"}})),
                    &context
                )
                .is_ok()
        );
        assert!(
            DefaultValidator
                .validate_with_payloads(
                    definition.clone(),
                    &payload(json!({"jsonSchemaFrom":"/schema"})),
                    &context
                )
                .is_ok()
        );
        assert!(
            DefaultValidator
                .validate_with_payloads(
                    definition,
                    &payload(json!({"jsonSchema":{"properties":{"handover":{}}}})),
                    &context
                )
                .is_err()
        );
    }
    #[test]
    fn entry_modes_are_exclusive() {
        assert!(validate_entry_modes(false, false, false).is_ok());
        assert!(validate_entry_modes(true, false, false).is_ok());
        assert!(validate_entry_modes(false, true, false).is_ok());
        assert!(validate_entry_modes(false, false, true).is_ok());
        assert!(validate_entry_modes(true, true, false).is_err());
        assert!(validate_entry_modes(false, true, true).is_err());
    }
    #[test]
    fn fanout_transition_checks_dependency_graph() {
        let make = |branches| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1","target":{"kind":"fanout","targetStepId":"n1","joinStepId":"n1","fanoutDecl":{"groupId":"g", "itemsFrom":"/items", "branches":branches}}}]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            DefaultValidator
                .validate(
                    make(json!([{"id":"a"},{"id":"b","dependsOn":["a"]}])),
                    &context
                )
                .is_ok()
        );
        assert!(
            DefaultValidator
                .validate(
                    make(json!([{"id":"a","dependsOn":["b"]},{"id":"b","dependsOn":["a"]}])),
                    &context
                )
                .is_err()
        );
    }
    #[test]
    fn dynamic_transition_checks_static_policy() {
        let make = |max_iterations| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"}], "transitions":[{"fromStepId":"n1","target":{"kind":"dynamicWorkflow","policy":{"maxIterations":max_iterations}}}]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(DefaultValidator.validate(make(1), &context).is_ok());
        assert!(DefaultValidator.validate(make(0), &context).is_err());
    }

    #[test]
    fn agent_workflow_and_semantic_exclusions() {
        let context = ValidationContext {
            catalog: &PluginCatalog::default(),
            actions: &[],
        };
        let make = |node| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[node]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let agent =
            make(json!({"id":"n1", "kind":"agent", "stallRecovery":{"stallThresholdSeconds":120}}));
        assert!(DefaultValidator.validate(agent, &context).is_ok());
        for node in [
            json!({"id":"n1", "kind":"projection", "placement":"remote"}),
            json!({"id":"n1", "kind":"agent", "nativeStructuredOutput":true, "sessionPolicy":{"mode":"reuse"}}),
            json!({"id":"n1", "kind":"agent", "jsonSchema":{}, "jsonSchemaFrom":"x"}),
            json!({"id":"n1", "kind":"agent", "jsonSchema":{"properties":{"handover":{"type":"string"}}}}),
            json!({"id":"n1", "kind":"agent", "timeoutMs":30.0}),
        ] {
            assert!(DefaultValidator.validate(make(node), &context).is_err());
        }
        let source = serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1", "kind":"agent"}], "transitions":[{"fromStepId":"n1", "target":{"kind":"local", "toStepId":"n1", "condition":"payload.ok == true"}}]})).unwrap();
        assert!(
            DefaultValidator
                .validate(
                    crate::model::WorkflowDefinition::materialize(source).unwrap(),
                    &context
                )
                .is_ok()
        );
    }
    #[test]
    fn supplied_payloads_are_checked_against_nodes() {
        let context = ValidationContext {
            catalog: &PluginCatalog::default(),
            actions: &[],
        };
        let source =
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n1", "kind":"agent"}]}))
                .unwrap();
        let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
        let id = crate::model::NodeId::new("n1").unwrap();
        let valid = NodePayloads::from([(id.clone(), json!({"prompt":"do work", "variables":{}}))]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition.clone(), &valid, &context)
                .is_ok()
        );
        let bad = NodePayloads::from([(id, json!({"prompt":false}))]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition.clone(), &bad, &context)
                .is_err()
        );
        let missing =
            NodePayloads::from([(crate::model::NodeId::new("missing").unwrap(), json!({}))]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition, &missing, &context)
                .is_err()
        );
    }
    #[test]
    fn rejects_unsupported_output_schema_keywords() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let source =
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap();
        let definition = crate::model::WorkflowDefinition::materialize(source).unwrap();
        let payloads = NodePayloads::from([(
            crate::model::NodeId::new("n").unwrap(),
            json!({"output":{"jsonSchema":{"not":{}}}}),
        )]);
        assert!(
            DefaultValidator
                .validate_with_payloads(definition, &payloads, &context)
                .is_err()
        );
    }

    #[test]
    fn supported_plugin_is_bound_and_unknown_node_fields_fail_closed() {
        let id = crate::model::PluginId::new("noko/test").unwrap();
        let catalog = PluginCatalog {
            allowed: std::collections::BTreeSet::from([id]),
        };
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let make = |node| {
            let source = serde_json::from_value(json!({"id":"demo", "nodes":[node]})).unwrap();
            crate::model::WorkflowDefinition::materialize(source).unwrap()
        };
        let accepted = DefaultValidator
            .validate(
                make(json!({"id":"n1", "kind":"plugin", "pluginId":"noko/test"})),
                &context,
            )
            .unwrap();
        assert!(matches!(
            accepted.steps[0].plugin_target,
            Some(AuthorizedPluginTarget::BuiltIn { .. })
        ));
        assert!(DefaultValidator.validate(make(json!({"id":"n1", "kind":"plugin", "pluginId":"noko/test", "sandbox":{}, "container":{}})), &context).is_err());
    }
}
