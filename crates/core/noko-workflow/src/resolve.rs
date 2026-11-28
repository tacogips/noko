//! Pure workflow payload resolution and validation.

use crate::{
    model::{AuthoredWorkflow, WorkflowDefinition},
    validate::{
        DefaultValidator, ValidatedWorkflow, ValidationContext, ValidationIssue,
        validate_authored_typed, validate_raw_value,
    },
};
use serde_json::Value;

/// Decode, materialize and validate a temporary workflow value using trusted host context.
/// Dynamic dispatch must separately enforce its parent privilege and resource bounds.
pub fn resolve_temporary(
    payload: Value,
    context: &ValidationContext<'_>,
) -> Result<ValidatedWorkflow, Vec<ValidationIssue>> {
    validate_raw_value(&payload)?;
    let authored: AuthoredWorkflow = serde_json::from_value(payload.clone()).map_err(|error| {
        vec![ValidationIssue {
            path: "".into(),
            code: "type".into(),
            message: error.to_string(),
        }]
    })?;
    validate_authored_typed(&authored)?;
    let definition = WorkflowDefinition::materialize(authored).map_err(|error| {
        vec![ValidationIssue {
            path: "/steps".into(),
            code: "invalidId".into(),
            message: error.to_string(),
        }]
    })?;
    DefaultValidator.validate(definition, context)
}

fn dynamic_node_count(authored: &AuthoredWorkflow) -> usize {
    authored
        .nodes
        .iter()
        .chain(&authored.node_registry)
        .map(|node| &node.id)
        .collect::<std::collections::BTreeSet<_>>()
        .len()
}

/// Resolve a dynamic workflow after applying the emitting parent's bounds.
pub fn resolve_dynamic_temporary(
    payload: Value,
    policy: &crate::dynamic::DynamicPolicy,
    iteration: u64,
    parent: &crate::dynamic::ParentConstraints,
    context: &ValidationContext<'_>,
) -> Result<ValidatedWorkflow, Vec<ValidationIssue>> {
    validate_raw_value(&payload)?;
    let mut authored: AuthoredWorkflow =
        serde_json::from_value(payload.clone()).map_err(|error| {
            vec![ValidationIssue {
                path: "".into(),
                code: "type".into(),
                message: error.to_string(),
            }]
        })?;
    validate_authored_typed(&authored)?;
    let node_count = dynamic_node_count(&authored);
    crate::dynamic::check(policy, iteration, &authored.id, node_count).map_err(|error| {
        vec![ValidationIssue {
            path: "/dynamicPolicy".into(),
            code: "invalidPolicy".into(),
            message: error.to_string(),
        }]
    })?;
    let settings = crate::dynamic::settings::Settings::from_attributes(&policy.attributes)
        .map_err(|error| {
            vec![ValidationIssue {
                path: "/dynamicPolicy".into(),
                code: "invalidPolicy".into(),
                message: error.to_string(),
            }]
        })?;
    crate::dynamic::settings::check_envelope(
        &settings,
        &payload,
        &authored,
        &crate::validate::NodePayloads::new(),
        parent,
    )
    .map_err(|error| {
        vec![ValidationIssue {
            path: "/dynamicPolicy".into(),
            code: "invalidPolicy".into(),
            message: error.to_string(),
        }]
    })?;
    crate::dynamic::apply_parent_constraints(&mut authored, parent).map_err(|error| {
        vec![ValidationIssue {
            path: "/parentConstraints".into(),
            code: "invalidPolicy".into(),
            message: error.to_string(),
        }]
    })?;
    let definition = WorkflowDefinition::materialize(authored).map_err(|error| {
        vec![ValidationIssue {
            path: "/steps".into(),
            code: "invalidId".into(),
            message: error.to_string(),
        }]
    })?;
    let mut validated = DefaultValidator.validate(definition, context)?;
    validated.dynamic_child_step_budget = Some(settings.child_step_budget());
    Ok(validated)
}

/// Resolve a dynamic workflow together with already resolved registry payloads.
pub fn resolve_dynamic_temporary_with_payloads(
    payload: Value,
    policy: &crate::dynamic::DynamicPolicy,
    iteration: u64,
    parent: &crate::dynamic::ParentConstraints,
    payloads: &crate::validate::NodePayloads,
    context: &ValidationContext<'_>,
) -> Result<(ValidatedWorkflow, crate::validate::NodePayloads), Vec<ValidationIssue>> {
    validate_raw_value(&payload)?;
    let mut authored: AuthoredWorkflow =
        serde_json::from_value(payload.clone()).map_err(|error| {
            vec![ValidationIssue {
                path: "".into(),
                code: "type".into(),
                message: error.to_string(),
            }]
        })?;
    validate_authored_typed(&authored)?;
    let count = dynamic_node_count(&authored);
    crate::dynamic::check(policy, iteration, &authored.id, count).map_err(|error| {
        vec![ValidationIssue {
            path: "/dynamicPolicy".into(),
            code: "invalidPolicy".into(),
            message: error.to_string(),
        }]
    })?;
    let settings = crate::dynamic::settings::Settings::from_attributes(&policy.attributes)
        .map_err(|error| {
            vec![ValidationIssue {
                path: "/dynamicPolicy".into(),
                code: "invalidPolicy".into(),
                message: error.to_string(),
            }]
        })?;
    crate::dynamic::settings::check_envelope(&settings, &payload, &authored, payloads, parent)
        .map_err(|error| {
            vec![ValidationIssue {
                path: "/dynamicPolicy".into(),
                code: "invalidPolicy".into(),
                message: error.to_string(),
            }]
        })?;
    let mut resolved = payloads.clone();
    crate::dynamic::apply_parent_constraints_with_payloads(&mut authored, &mut resolved, parent)
        .map_err(|error| {
            vec![ValidationIssue {
                path: "/parentConstraints".into(),
                code: "invalidPolicy".into(),
                message: error.to_string(),
            }]
        })?;
    let definition = WorkflowDefinition::materialize(authored).map_err(|error| {
        vec![ValidationIssue {
            path: "/steps".into(),
            code: "invalidId".into(),
            message: error.to_string(),
        }]
    })?;
    let mut validated = DefaultValidator.validate_with_payloads(definition, &resolved, context)?;
    validated.dynamic_child_step_budget = Some(settings.child_step_budget());
    Ok((validated, resolved))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::validate::PluginCatalog;
    use serde_json::json;
    #[test]
    fn dynamic_resolution_preserves_parent_constraints() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let id = crate::model::WorkflowId::new("child").unwrap();
        let policy = crate::dynamic::DynamicPolicy {
            max_iterations: 2,
            max_nodes: Some(2),
            allowed_workflows: Some(vec![id]),
            attributes:
                json!({"allow":{"nodeTypes":["agent", "command"]}, "limits":{"childMaxSteps":7}})
                    .as_object()
                    .unwrap()
                    .clone(),
        };
        let parent = crate::dynamic::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: serde_json::from_value(json!({"preset":"none"})).unwrap(),
            parent_backends: vec![crate::instance::Backend::CodexAgent],
            parent_models: vec!["model".into()],
            node_timeout_ms: Some(500),
            max_loop_iterations: Some(3),
        };
        let payload = json!({"id":"child", "maxLoopIterations":9, "nodes":[{"id":"n", "kind":"agent", "agentSandbox":"danger-full-access", "agentToolPolicy":{"preset":"web-search"}, "timeoutMs":1000}, {"id":"c", "kind":"command", "command":"true", "timeoutMs":2000}], "steps":[{"id":"s", "nodeId":"n", "timeoutMs":3000}, {"id":"cs", "nodeId":"c"}]});
        let payloads = crate::validate::NodePayloads::from([(
            crate::model::NodeId::new("n").unwrap(),
            json!({"nodeType":"agent", "executionBackend":"codex-agent", "model":"model"}),
        )]);
        let (result, _) = resolve_dynamic_temporary_with_payloads(
            payload.clone(),
            &policy,
            1,
            &parent,
            &payloads,
            &context,
        )
        .unwrap();
        assert_eq!(result.dynamic_child_step_budget, Some(7));
        let crate::model::NodeKind::Agent(agent) = &result.definition.authored().nodes[0].kind
        else {
            panic!("expected agent");
        };
        assert_eq!(agent.attributes["agentSandbox"], json!("read-only"));
        assert_eq!(agent.attributes["agentToolPolicy"]["preset"], json!("none"));
        assert_eq!(agent.attributes["timeoutMs"], 500);
        let crate::model::NodeKind::Command(command) = &result.definition.authored().nodes[1].kind
        else {
            panic!("expected command");
        };
        assert_eq!(command.attributes["timeoutMs"], 500);
        assert_eq!(result.definition.steps()[0].attributes["timeoutMs"], 500);
        assert_eq!(
            result.definition.authored().attributes["maxLoopIterations"],
            3
        );
        assert!(
            resolve_dynamic_temporary_with_payloads(
                payload, &policy, 3, &parent, &payloads, &context
            )
            .is_err()
        );
    }
    #[test]
    fn temporary_workflow_uses_all_validation_boundaries() {
        let catalog = PluginCatalog::default();
        let context = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        assert!(
            resolve_temporary(
                json!({"id":"demo","nodes":[{"id":"n","kind":"agent"}]}),
                &context
            )
            .is_ok()
        );
        assert!(resolve_temporary(json!({"id":"demo","nodes":[{"id":"n","kind":"agent","stallRecovery":{"enabled":"yes"}}]}), &context).is_err());
    }
    #[test]
    fn dynamic_registry_payload_gets_parent_constraints() {
        let id = crate::model::NodeId::new("n").unwrap();
        let inputs = crate::validate::NodePayloads::from([(
            id.clone(),
            json!({"nodeType":"agent", "executionBackend":"codex-agent", "model":"model", "agentSandbox":"danger-full-access", "timeoutMs":900}),
        )]);
        let policy = crate::dynamic::DynamicPolicy {
            max_iterations: 1,
            max_nodes: Some(1),
            allowed_workflows: Some(vec![crate::model::WorkflowId::new("child").unwrap()]),
            attributes: serde_json::Map::new(),
        };
        let parent = crate::dynamic::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: serde_json::from_value(json!({"preset":"none"})).unwrap(),
            parent_backends: vec![crate::instance::Backend::CodexAgent],
            parent_models: vec!["model".into()],
            node_timeout_ms: Some(100),
            max_loop_iterations: None,
        };
        let catalog = PluginCatalog::default();
        let (_, output) = resolve_dynamic_temporary_with_payloads(json!({"id":"child", "nodeRegistry":[{"id":"n", "nodeFile":"node.json"}], "steps":[{"id":"s", "nodeId":"n"}]}), &policy, 1, &parent, &inputs, &ValidationContext { catalog: &catalog, actions: &[] }).unwrap();
        assert_eq!(output[&id]["agentSandbox"], "read-only");
        assert_eq!(output[&id]["timeoutMs"], 100);
        assert_eq!(inputs[&id]["agentSandbox"], "danger-full-access");
    }
    #[test]
    fn dynamic_inline_payload_cannot_override_parent_mode() {
        let id = crate::model::NodeId::new("n").unwrap();
        let inputs = crate::validate::NodePayloads::from([(
            id.clone(),
            json!({"nodeType":"agent", "executionBackend":"codex-agent", "model":"model", "agentSandbox":"danger-full-access"}),
        )]);
        let policy = crate::dynamic::DynamicPolicy {
            max_iterations: 1,
            max_nodes: Some(1),
            allowed_workflows: Some(vec![crate::model::WorkflowId::new("child").unwrap()]),
            attributes: serde_json::Map::new(),
        };
        let parent = crate::dynamic::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![crate::instance::Backend::CodexAgent],
            parent_models: vec!["model".into()],
            node_timeout_ms: None,
            max_loop_iterations: None,
        };
        let catalog = PluginCatalog::default();
        let (_, result) = resolve_dynamic_temporary_with_payloads(
            json!({"id":"child", "nodes":[{"id":"n", "kind":"agent"}]}),
            &policy,
            1,
            &parent,
            &inputs,
            &ValidationContext {
                catalog: &catalog,
                actions: &[],
            },
        )
        .unwrap();
        assert_eq!(result[&id]["agentSandbox"], "read-only");
    }
    #[test]
    fn dynamic_node_limit_counts_registry_metadata_once() {
        let authored: AuthoredWorkflow = serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":"agent"}], "nodeRegistry":[{"id":"n", "nodeFile":"node.json"}]})).unwrap();
        assert_eq!(dynamic_node_count(&authored), 1);
    }
    #[test]
    fn dynamic_registry_plugin_is_allowlisted_bound_and_timeout_limited() {
        let plugin = crate::model::PluginId::new("noko/example").unwrap();
        let policy = crate::dynamic::DynamicPolicy {
            max_iterations: 1,
            max_nodes: Some(1),
            allowed_workflows: Some(vec![crate::model::WorkflowId::new("child").unwrap()]),
            attributes: json!({"allow":{"nodeTypes":["plugin"], "plugins":["noko/example"]}})
                .as_object()
                .unwrap()
                .clone(),
        };
        let parent = crate::dynamic::ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![],
            parent_models: vec![],
            node_timeout_ms: Some(100),
            max_loop_iterations: None,
        };
        let catalog = PluginCatalog {
            allowed: std::collections::BTreeSet::from([plugin]),
        };
        let (result, _) = resolve_dynamic_temporary_with_payloads(json!({"id":"child", "nodeRegistry":[{"id":"n", "kind":"task", "plugin":{"name":"noko/example"}}], "steps":[{"id":"s", "nodeId":"n"}]}), &policy, 1, &parent, &crate::validate::NodePayloads::new(), &ValidationContext { catalog: &catalog, actions: &[] }).unwrap();
        assert!(result.steps[0].plugin_target.is_some());
        assert_eq!(result.definition.steps()[0].attributes["timeoutMs"], 100);
    }
}
