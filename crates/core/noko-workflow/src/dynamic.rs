//! Bounded dynamic workflow admission policy.

pub mod settings;
use crate::model::WorkflowId;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use thiserror::Error;

/// Bounds and allowed identities for a dynamic workflow invocation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DynamicPolicy {
    #[serde(default = "default_max_iterations")]
    pub max_iterations: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_nodes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allowed_workflows: Option<Vec<WorkflowId>>,
    #[serde(flatten)]
    pub attributes: Map<String, Value>,
}

fn default_max_iterations() -> u64 {
    4
}

/// Dynamic workflow policy rejection.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DynamicError {
    #[error("dynamic workflow iteration limit exceeded")]
    IterationsExceeded,
    #[error("dynamic workflow node limit exceeded")]
    NodesExceeded,
    #[error("dynamic workflow is not allowed")]
    WorkflowNotAllowed,
    #[error("unsupported dynamic policy field")]
    UnsupportedField,
    #[error("dynamic policy limit must be positive")]
    InvalidLimit,
    #[error("invalid parent policy or generated workflow setting")]
    InvalidParentConstraint,
    #[error("dynamic definition size limit exceeded")]
    DefinitionBytesExceeded,
    #[error("dynamic step limit exceeded")]
    StepsExceeded,
    #[error("dynamic node type is not allowed")]
    DisallowedNodeType,
    #[error("dynamic backend is not allowed")]
    DisallowedBackend,
    #[error("dynamic model is not allowed")]
    DisallowedModel,
    #[error("dynamic plugin is not allowed")]
    DisallowedPlugin,
}

/// Privilege and resource ceilings inherited from the emitting agent.
#[derive(Debug, Clone, PartialEq)]
pub struct ParentConstraints {
    pub agent_sandbox: crate::instance::AgentSandbox,
    pub agent_tool_policy: crate::model::AgentToolPolicy,
    pub parent_backends: Vec<crate::instance::Backend>,
    pub parent_models: Vec<String>,
    pub node_timeout_ms: Option<u64>,
    pub max_loop_iterations: Option<u64>,
}

/// Apply the emitting agent's privileges and ceilings to a generated workflow.
pub fn apply_parent_constraints(
    workflow: &mut crate::model::AuthoredWorkflow,
    parent: &ParentConstraints,
) -> Result<(), DynamicError> {
    apply_parent_constraints_inner(workflow, parent, false)
}

fn apply_parent_constraints_inner(
    workflow: &mut crate::model::AuthoredWorkflow,
    parent: &ParentConstraints,
    resolved_registry: bool,
) -> Result<(), DynamicError> {
    if parent.node_timeout_ms == Some(0) {
        return Err(DynamicError::InvalidParentConstraint);
    }
    let mut staged = workflow.clone();
    for node in staged
        .nodes
        .iter_mut()
        .chain(staged.node_registry.iter_mut())
    {
        if let crate::model::NodeKind::Agent(agent) = &mut node.kind {
            agent.attributes.insert(
                "agentSandbox".into(),
                serde_json::to_value(&parent.agent_sandbox)
                    .map_err(|_| DynamicError::InvalidParentConstraint)?,
            );
            agent.attributes.insert(
                "agentToolPolicy".into(),
                serde_json::to_value(&parent.agent_tool_policy)
                    .map_err(|_| DynamicError::InvalidParentConstraint)?,
            );
        }
        let attrs = match &mut node.kind {
            crate::model::NodeKind::Agent(value) => &mut value.attributes,
            crate::model::NodeKind::Command(value) => &mut value.attributes,
            crate::model::NodeKind::Container(value) => &mut value.attributes,
            crate::model::NodeKind::Plugin(value) => &mut value.attributes,
            crate::model::NodeKind::Projection(value) => &mut value.attributes,
            crate::model::NodeKind::Sleep(value) => &mut value.attributes,
            crate::model::NodeKind::Registry(_) if resolved_registry => continue,
            crate::model::NodeKind::Registry(_) => {
                return Err(DynamicError::InvalidParentConstraint);
            }
        };
        if let Some(limit) = parent.node_timeout_ms {
            let existing = attrs
                .get("timeoutMs")
                .map(|value| value.as_u64().ok_or(DynamicError::InvalidParentConstraint))
                .transpose()?;
            attrs.insert(
                "timeoutMs".into(),
                Value::from(existing.map_or(limit, |value| value.min(limit))),
            );
        }
    }
    if let Some(limit) = parent.node_timeout_ms
        && let Some(steps) = &mut staged.steps
    {
        for step in steps {
            let existing = step
                .attributes
                .get("timeoutMs")
                .map(|value| value.as_u64().ok_or(DynamicError::InvalidParentConstraint))
                .transpose()?;
            step.attributes.insert(
                "timeoutMs".into(),
                Value::from(existing.map_or(limit, |value| value.min(limit))),
            );
        }
    }
    if let Some(limit) = parent.max_loop_iterations {
        if let (Some(root), Some(default)) = (
            staged.attributes.get("maxLoopIterations"),
            staged.defaults.attributes.get("maxLoopIterations"),
        ) && root != default
        {
            return Err(DynamicError::InvalidParentConstraint);
        }
        let existing = staged
            .attributes
            .get("maxLoopIterations")
            .or_else(|| staged.defaults.attributes.get("maxLoopIterations"))
            .map(|value| value.as_u64().ok_or(DynamicError::InvalidParentConstraint))
            .transpose()?;
        let effective = Value::from(existing.map_or(limit, |value| value.min(limit)));
        if staged.defaults.attributes.contains_key("maxLoopIterations") {
            staged
                .defaults
                .attributes
                .insert("maxLoopIterations".into(), effective.clone());
        }
        staged
            .attributes
            .insert("maxLoopIterations".into(), effective);
    }
    *workflow = staged;
    Ok(())
}

/// Apply parent ceilings to resolved registry payloads and authored nodes atomically.
pub fn apply_parent_constraints_with_payloads(
    workflow: &mut crate::model::AuthoredWorkflow,
    payloads: &mut crate::validate::NodePayloads,
    parent: &ParentConstraints,
) -> Result<(), DynamicError> {
    let mut staged_workflow = workflow.clone();
    let mut staged_payloads = payloads.clone();
    for node in staged_workflow
        .nodes
        .iter()
        .chain(&staged_workflow.node_registry)
    {
        let registry = matches!(node.kind, crate::model::NodeKind::Registry(_));
        let registry_plugin = matches!(&node.kind, crate::model::NodeKind::Registry(reference) if reference.plugin.is_some());
        let Some(payload) = staged_payloads.get_mut(&node.id) else {
            if registry && !registry_plugin {
                return Err(DynamicError::InvalidParentConstraint);
            }
            continue;
        };
        let object = payload
            .as_object_mut()
            .ok_or(DynamicError::InvalidParentConstraint)?;
        let kind = object.get("nodeType").and_then(Value::as_str);
        let agent = matches!(node.kind, crate::model::NodeKind::Agent(_))
            || kind == Some("agent")
            || (kind.is_none()
                && object
                    .get("executionBackend")
                    .and_then(Value::as_str)
                    .is_some());
        if registry
            && !agent
            && !matches!(
                kind,
                Some("command" | "container" | "sleep" | "user-action")
            )
            && !(registry_plugin && matches!(kind, Some("plugin" | "addon")))
        {
            return Err(DynamicError::InvalidParentConstraint);
        }
        if agent {
            object.insert(
                "agentSandbox".into(),
                serde_json::to_value(&parent.agent_sandbox)
                    .map_err(|_| DynamicError::InvalidParentConstraint)?,
            );
            object.insert(
                "agentToolPolicy".into(),
                serde_json::to_value(&parent.agent_tool_policy)
                    .map_err(|_| DynamicError::InvalidParentConstraint)?,
            );
        }
        if let Some(limit) = parent.node_timeout_ms {
            let previous = object
                .get("timeoutMs")
                .map(|value| value.as_u64().ok_or(DynamicError::InvalidParentConstraint))
                .transpose()?;
            object.insert(
                "timeoutMs".into(),
                Value::from(previous.map_or(limit, |old| old.min(limit))),
            );
        }
    }
    apply_parent_constraints_inner(&mut staged_workflow, parent, true)?;
    *workflow = staged_workflow;
    *payloads = staged_payloads;
    Ok(())
}

/// Validate static dynamic policy limits.
pub fn validate_policy(policy: &DynamicPolicy) -> Result<(), DynamicError> {
    settings::Settings::from_attributes(&policy.attributes)?;
    if !(1..=16).contains(&policy.max_iterations)
        || policy.max_nodes.is_some_and(|n| !(1..=32).contains(&n))
    {
        return Err(DynamicError::InvalidLimit);
    }
    Ok(())
}

/// Check iteration, node and workflow bounds before dynamic dispatch.
pub fn check(
    policy: &DynamicPolicy,
    iteration: u64,
    workflow_id: &WorkflowId,
    node_count: usize,
) -> Result<(), DynamicError> {
    validate_policy(policy)?;
    if iteration == 0 || iteration > policy.max_iterations {
        return Err(DynamicError::IterationsExceeded);
    }
    let settings = settings::Settings::from_attributes(&policy.attributes)?;
    let nested = settings.limits.as_ref().and_then(|limits| limits.max_nodes);
    let limit = match (policy.max_nodes, nested) {
        (Some(a), Some(b)) => a.min(b),
        (Some(a), None) | (None, Some(a)) => a,
        (None, None) => settings.node_limit(),
    };
    if u64::try_from(node_count).map_or(true, |count| count > limit) {
        return Err(DynamicError::NodesExceeded);
    }
    if policy
        .allowed_workflows
        .as_ref()
        .is_some_and(|allowed| !allowed.contains(workflow_id))
    {
        return Err(DynamicError::WorkflowNotAllowed);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounds_and_allowlist_fail_closed() {
        let workflow = WorkflowId::new("allowed").unwrap();
        let policy = DynamicPolicy {
            max_iterations: 2,
            max_nodes: Some(3),
            allowed_workflows: Some(vec![workflow.clone()]),
            attributes: Map::new(),
        };
        assert!(check(&policy, 2, &workflow, 3).is_ok());
        assert_eq!(
            check(&policy, 3, &workflow, 3),
            Err(DynamicError::IterationsExceeded)
        );
        assert_eq!(
            check(&policy, 1, &workflow, 4),
            Err(DynamicError::NodesExceeded)
        );
        assert_eq!(
            check(&policy, 1, &WorkflowId::new("other").unwrap(), 1),
            Err(DynamicError::WorkflowNotAllowed)
        );
    }
    #[test]
    fn unresolved_registry_dynamic_node_fails_without_mutation() {
        let mut workflow: crate::model::AuthoredWorkflow = serde_json::from_value(
            serde_json::json!({"id":"w", "nodeRegistry":[{"id":"n", "nodeFile":"node.json"}]}),
        )
        .unwrap();
        let original = workflow.clone();
        let parent = ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![],
            parent_models: vec![],
            node_timeout_ms: Some(100),
            max_loop_iterations: Some(2),
        };
        assert_eq!(
            apply_parent_constraints(&mut workflow, &parent),
            Err(DynamicError::InvalidParentConstraint)
        );
        assert_eq!(workflow, original);
    }
    #[test]
    fn staged_registry_payload_failure_is_atomic() {
        let mut workflow: crate::model::AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"w", "nodeRegistry":[{"id":"a", "nodeFile":"a.json"}, {"id":"b", "nodeFile":"b.json"}]})).unwrap();
        let mut payloads = crate::validate::NodePayloads::from([(
            crate::model::NodeId::new("a").unwrap(),
            serde_json::json!({"nodeType":"agent", "agentSandbox":"danger-full-access"}),
        )]);
        let original_workflow = workflow.clone();
        let original_payloads = payloads.clone();
        let parent = ParentConstraints {
            agent_sandbox: crate::instance::AgentSandbox::ReadOnly,
            agent_tool_policy: crate::model::AgentToolPolicy::default(),
            parent_backends: vec![],
            parent_models: vec![],
            node_timeout_ms: Some(100),
            max_loop_iterations: None,
        };
        assert_eq!(
            apply_parent_constraints_with_payloads(&mut workflow, &mut payloads, &parent),
            Err(DynamicError::InvalidParentConstraint)
        );
        assert_eq!(workflow, original_workflow);
        assert_eq!(payloads, original_payloads);
    }
    #[test]
    fn defaults_and_hard_ceilings_are_enforced() {
        let id = WorkflowId::new("allowed").unwrap();
        let policy: DynamicPolicy =
            serde_json::from_value(serde_json::json!({"allowedWorkflows":["allowed"]})).unwrap();
        assert_eq!(policy.max_iterations, 4);
        let unrestricted: DynamicPolicy = serde_json::from_value(serde_json::json!({})).unwrap();
        assert!(check(&unrestricted, 1, &id, 1).is_ok());
        let denied: DynamicPolicy =
            serde_json::from_value(serde_json::json!({"allowedWorkflows":[]})).unwrap();
        assert_eq!(
            check(&denied, 1, &id, 1),
            Err(DynamicError::WorkflowNotAllowed)
        );
        assert!(check(&policy, 4, &id, 8).is_ok());
        assert_eq!(check(&policy, 4, &id, 9), Err(DynamicError::NodesExceeded));
        let mut invalid = policy;
        invalid.max_iterations = 17;
        assert_eq!(validate_policy(&invalid), Err(DynamicError::InvalidLimit));
        invalid.max_iterations = 4;
        invalid.max_nodes = Some(33);
        assert_eq!(validate_policy(&invalid), Err(DynamicError::InvalidLimit));
    }
}
