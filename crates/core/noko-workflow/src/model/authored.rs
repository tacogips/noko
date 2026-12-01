//! Authored and materialized workflow graph foundations.

use super::{
    NodeId, NodeKind, StallRecoveryPolicy, StepId, StepTransition, Transition, TransitionTarget,
    WorkflowId,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Workflow-level memory declaration.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MemoryDeclaration {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purpose: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data_schema: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_limit: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub history_retention: Option<u64>,
}

/// Trigger defaults retained for typed validation by their owning boundary.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TriggerDefaults {
    #[serde(flatten)]
    pub settings: serde_json::Map<String, Value>,
}

/// Workflow admission configuration.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Admission {
    pub directory_environment: String,
    pub capacity: u32,
    #[serde(default = "default_admission_weight")]
    pub weight: u32,
    #[serde(default = "default_admission_wait")]
    pub wait_timeout_seconds: u32,
    #[serde(default)]
    pub minimum_remaining_seconds: u32,
}
const fn default_admission_weight() -> u32 {
    1
}
const fn default_admission_wait() -> u32 {
    600
}

/// Workflow-level inherited defaults.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkflowDefaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stall_recovery: Option<StallRecoveryPolicy>,
    #[serde(flatten)]
    pub attributes: serde_json::Map<String, Value>,
}

/// Minimal authored node reference. Node-specific data is retained for later validation.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeRef {
    pub id: NodeId,
    pub kind: NodeKind,
    pub stall_recovery: Option<StallRecoveryPolicy>,
}

impl Serialize for NodeRef {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::Error;
        let mut value = serde_json::to_value(&self.kind).map_err(S::Error::custom)?;
        let object = value
            .as_object_mut()
            .ok_or_else(|| S::Error::custom("node kind must be an object"))?;
        if matches!(self.kind, NodeKind::Registry(_)) {
            object.remove("kind");
            if let Some(kind) = object.remove("registryKind") {
                object.insert("kind".into(), kind);
            }
        }
        object.insert(
            "id".into(),
            serde_json::to_value(&self.id).map_err(S::Error::custom)?,
        );
        if let Some(stall) = &self.stall_recovery {
            object.insert(
                "stallRecovery".into(),
                serde_json::to_value(stall).map_err(S::Error::custom)?,
            );
        }
        value.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for NodeRef {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        use serde::de::Error;
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Wire {
            id: NodeId,
            #[serde(flatten)]
            kind: NodeKind,
            #[serde(default)]
            stall_recovery: Option<StallRecoveryPolicy>,
        }
        let mut value = Value::deserialize(deserializer)?;
        let object = value
            .as_object_mut()
            .ok_or_else(|| D::Error::custom("node must be an object"))?;
        if object.get("kind").and_then(Value::as_str) == Some("registry") {
            return Err(D::Error::custom("invalid registry kind"));
        }
        let is_reference = object
            .get("kind")
            .and_then(Value::as_str)
            .is_some_and(|kind| {
                matches!(
                    kind,
                    "task" | "branch-judge" | "loop-judge" | "input" | "output"
                )
            })
            || (object.get("kind").is_none()
                && !object.contains_key("plugin")
                && !object.contains_key("addon"));
        if is_reference {
            if let Some(kind) = object.remove("kind") {
                object.insert("registryKind".into(), kind);
            }
            object.insert("kind".into(), Value::String("registry".into()));
        }
        if object.contains_key("plugin") && object.contains_key("addon") {
            return Err(D::Error::custom("conflicting plugin declarations"));
        }
        if !is_reference
            && let Some(plugin) = object.remove("plugin").or_else(|| object.remove("addon"))
        {
            let plugin = plugin
                .as_object()
                .ok_or_else(|| D::Error::custom("plugin declaration must be an object"))?;
            if object
                .get("kind")
                .and_then(Value::as_str)
                .is_some_and(|kind| !matches!(kind, "plugin" | "addon"))
            {
                return Err(D::Error::custom("conflicting node kind"));
            }
            object.insert("kind".into(), Value::String("plugin".into()));
            for (key, value) in plugin {
                let canonical = match key.as_str() {
                    "name" | "addonId" | "pluginId" => "pluginId",
                    _ => key.as_str(),
                };
                if object.contains_key(canonical) {
                    return Err(D::Error::custom("conflicting plugin field"));
                }
                object.insert(canonical.to_owned(), value.clone());
            }
        }
        let wire: Wire = serde_json::from_value(value).map_err(D::Error::custom)?;
        Ok(Self {
            id: wire.id,
            kind: wire.kind,
            stall_recovery: wire.stall_recovery,
        })
    }
}

/// An authored step and its referenced node.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepRef {
    pub id: StepId,
    pub node_id: NodeId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stall_recovery: Option<StallRecoveryPolicy>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub transitions: Vec<StepTransition>,
    #[serde(flatten)]
    pub attributes: serde_json::Map<String, Value>,
}

/// Source workflow prior to inheritance and materialization.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthoredWorkflow {
    #[serde(alias = "workflowId")]
    pub id: WorkflowId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub required_environment: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extends: Option<WorkflowId>,
    #[serde(default)]
    pub defaults: WorkflowDefaults,
    #[serde(default)]
    pub nodes: Vec<NodeRef>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub node_registry: Vec<NodeRef>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steps: Option<Vec<StepRef>>,
    #[serde(default)]
    pub transitions: Vec<Transition>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub memories: Vec<MemoryDeclaration>,
    #[serde(default, rename = "loop", skip_serializing_if = "Option::is_none")]
    pub loop_metadata: Option<crate::loop_model::Metadata>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handover: Option<crate::handover::HandoverDeclaration>,
    #[serde(default, skip_serializing_if = "trigger_defaults_empty")]
    pub trigger_defaults: TriggerDefaults,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub admission: Option<Admission>,
    #[serde(flatten)]
    pub attributes: serde_json::Map<String, Value>,
}

fn trigger_defaults_empty(value: &TriggerDefaults) -> bool {
    value.settings.is_empty()
}

/// Materialized graph with an explicit step list.
#[derive(Debug, Clone)]
pub struct WorkflowDefinition {
    authored: AuthoredWorkflow,
    steps: Vec<StepRef>,
    transitions: Vec<Transition>,
    lease: Option<ExecutionLease>,
    source: Option<WorkflowSourcePin>,
}

/// Host-captured mutable registry source for an admitted execution.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkflowSourcePin {
    pub origin_id: String,
    pub mutable_registry_digest: String,
    pub definition_revision: String,
}

impl PartialEq for WorkflowDefinition {
    fn eq(&self, other: &Self) -> bool {
        self.authored == other.authored
            && self.steps == other.steps
            && self.transitions == other.transitions
    }
}

// An opaque lifetime guard is deliberately excluded from semantic graph equality.
#[derive(Clone)]
struct ExecutionLease {
    _lease: std::sync::Arc<dyn Send + Sync>,
}
impl std::fmt::Debug for ExecutionLease {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ExecutionLease")
    }
}
impl PartialEq for ExecutionLease {
    fn eq(&self, _: &Self) -> bool {
        true
    }
}

/// Materialization failed before a graph could be built.
#[derive(Debug, thiserror::Error)]
pub enum MaterializeError {
    #[error(transparent)]
    InvalidId(#[from] super::IdentifierError),
    #[error("step transition has conflicting targets")]
    ConflictingTargets,
    #[error("fanout transition requires a join step")]
    MissingFanoutJoin,
}

impl WorkflowDefinition {
    /// Materialize a resolved workflow, synthesizing a step for each node if omitted.
    pub fn materialize(mut authored: AuthoredWorkflow) -> Result<Self, MaterializeError> {
        for node in &mut authored.nodes {
            if let Some(registry) = authored
                .node_registry
                .iter()
                .find(|registry| registry.id == node.id)
            {
                node.stall_recovery = crate::inherit::merge_stall(
                    registry.stall_recovery.clone(),
                    node.stall_recovery.clone(),
                );
            }
        }
        let steps = match &authored.steps {
            Some(steps) => steps.clone(),
            None => authored
                .nodes
                .iter()
                .map(|node| {
                    Ok(StepRef {
                        id: StepId::new(node.id.as_str())?,
                        node_id: node.id.clone(),
                        stall_recovery: node.stall_recovery.clone(),
                        transitions: Vec::new(),
                        attributes: serde_json::Map::new(),
                    })
                })
                .collect::<Result<Vec<_>, super::IdentifierError>>()?,
        };
        let mut transitions = authored.transitions.clone();
        for step in &steps {
            for transition in &step.transitions {
                if transition.dynamic_workflow.is_some()
                    && (transition.fanout.is_some() || transition.to_workflow_id.is_some())
                {
                    return Err(MaterializeError::ConflictingTargets);
                }
                let condition = transition.condition.clone();
                let label = transition.label.clone();
                let target = if let Some(policy) = &transition.dynamic_workflow {
                    TransitionTarget::DynamicWorkflow {
                        resume_step_id: transition.resume_step_id.clone(),
                        policy: policy.clone(),
                        condition,
                        label,
                    }
                } else if let Some(fanout_decl) = &transition.fanout {
                    let join_step_id = fanout_decl
                        .join_step_id
                        .clone()
                        .ok_or(MaterializeError::MissingFanoutJoin)?;
                    TransitionTarget::Fanout {
                        fanout_decl: Box::new(fanout_decl.clone()),
                        target_step_id: transition.to_step_id.clone(),
                        join_step_id,
                        external_workflow_id: transition.to_workflow_id.clone(),
                        condition,
                        label,
                    }
                } else if let Some(workflow_id) = &transition.to_workflow_id {
                    TransitionTarget::CrossWorkflow {
                        workflow_id: workflow_id.clone(),
                        entry_step_id: Some(transition.to_step_id.clone()),
                        resume_step_id: transition.resume_step_id.clone(),
                        condition,
                        label,
                    }
                } else {
                    if transition.resume_step_id.is_some() {
                        return Err(MaterializeError::ConflictingTargets);
                    }
                    TransitionTarget::Local {
                        to_step_id: transition.to_step_id.clone(),
                        condition,
                        label,
                    }
                };
                transitions.push(Transition {
                    from_step_id: step.id.clone(),
                    target,
                });
            }
        }
        Ok(Self {
            authored,
            steps,
            transitions,
            lease: None,
            source: None,
        })
    }
    /// Retain host-owned execution assets for the lifetime of this graph and its clones.
    #[must_use]
    pub fn with_execution_lease(mut self, lease: std::sync::Arc<dyn Send + Sync>) -> Self {
        self.lease = Some(ExecutionLease { _lease: lease });
        self
    }
    /// Attach provenance captured from the same immutable source as the graph.
    #[must_use]
    pub fn with_source_pin(mut self, source: WorkflowSourcePin) -> Self {
        self.source = Some(source);
        self
    }
    /// Return the host-captured source pin, if this is a mutable catalog workflow.
    #[must_use]
    pub fn source_pin(&self) -> Option<&WorkflowSourcePin> {
        self.source.as_ref()
    }
    /// Authored source used to materialize the definition.
    #[must_use]
    pub fn authored(&self) -> &AuthoredWorkflow {
        &self.authored
    }
    /// Immutable materialized steps.
    #[must_use]
    pub fn steps(&self) -> &[StepRef] {
        &self.steps
    }
    /// Immutable materialized transitions, including step-local declarations.
    #[must_use]
    pub fn transitions(&self) -> &[Transition] {
        &self.transitions
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn execution_lease_lives_until_last_graph_clone() {
        let value = std::sync::Arc::new(());
        let weak = std::sync::Arc::downgrade(&value);
        let authored =
            serde_json::from_value(serde_json::json!({"id":"demo", "nodes":[]})).unwrap();
        let definition = WorkflowDefinition::materialize(authored)
            .unwrap()
            .with_execution_lease(value.clone());
        let copy = definition.clone();
        drop(value);
        drop(definition);
        assert!(weak.upgrade().is_some());
        drop(copy);
        assert!(weak.upgrade().is_none());
    }
    #[test]
    fn workflow_id_legacy_alias_is_canonicalized() {
        let source: AuthoredWorkflow =
            serde_json::from_value(serde_json::json!({"workflowId":"demo", "nodes":[]})).unwrap();
        let encoded = serde_json::to_value(source).unwrap();
        assert_eq!(encoded["id"], "demo");
        assert!(encoded.get("workflowId").is_none());
        assert!(
            serde_json::from_value::<AuthoredWorkflow>(
                serde_json::json!({"id":"a", "workflowId":"b"})
            )
            .is_err()
        );
    }
    #[test]
    fn step_transitions_materialize_once_and_reject_conflicts() {
        let source: AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"demo", "nodes":[{"id":"n1","kind":"agent"},{"id":"n2","kind":"agent"}], "steps":[{"id":"s1","nodeId":"n1","transitions":[{"toStepId":"s2"},{"toStepId":"entry","toWorkflowId":"other","resumeStepId":"s2"}]},{"id":"s2","nodeId":"n2"}]})).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        assert_eq!(definition.transitions().len(), 2);
        assert!(
            matches!(&definition.transitions()[0].target, TransitionTarget::Local { to_step_id, .. } if to_step_id.as_str() == "s2")
        );
        assert!(
            matches!(&definition.transitions()[1].target, TransitionTarget::CrossWorkflow { workflow_id, .. } if workflow_id.as_str() == "other")
        );
        let again = WorkflowDefinition::materialize(definition.authored().clone()).unwrap();
        assert_eq!(again.transitions().len(), 2);
        let bad: AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"demo", "nodes":[{"id":"n","kind":"agent"}], "steps":[{"id":"s","nodeId":"n","transitions":[{"toStepId":"s","toWorkflowId":"other","dynamicWorkflow":{"maxIterations":1}}]}]})).unwrap();
        assert!(matches!(
            WorkflowDefinition::materialize(bad),
            Err(MaterializeError::ConflictingTargets)
        ));
    }
    #[test]
    fn synthesized_steps_include_registry_policy() {
        let source: AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"demo", "nodeRegistry":[{"id":"n1","kind":"agent","stallRecovery":{"checkIntervalSeconds":60,"stallThresholdSeconds":90}}], "nodes":[{"id":"n1","kind":"agent","stallRecovery":{"stallThresholdSeconds":120}}]})).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        let policy = definition.steps()[0].stall_recovery.as_ref().unwrap();
        assert_eq!(
            (
                policy.check_interval_seconds,
                policy.stall_threshold_seconds
            ),
            (Some(60), Some(120))
        );
    }
    #[test]
    fn legacy_plugin_aliases_serialize_canonically() {
        let node: NodeRef = serde_json::from_value(
            serde_json::json!({"id":"n1", "kind":"addon", "addonId":"vemna/git-commit"}),
        )
        .unwrap();
        let encoded = serde_json::to_value(node).unwrap();
        assert_eq!(encoded["kind"], "plugin");
        assert_eq!(encoded["pluginId"], "noko/git-commit");
        assert!(encoded.get("addonId").is_none());
        let nested: NodeRef = serde_json::from_value(serde_json::json!({"id":"n1", "addon":{"name":"riela/git-commit", "inputs":{"message":"hi"}}})).unwrap();
        let encoded = serde_json::to_value(nested).unwrap();
        assert_eq!(encoded["kind"], "plugin");
        assert_eq!(encoded["pluginId"], "noko/git-commit");
        assert!(encoded.get("addon").is_none());
        assert!(serde_json::from_value::<NodeRef>(serde_json::json!({"id":"n1", "plugin":{"name":"noko/a"}, "addon":{"name":"noko/b"}})).is_err());
    }
    #[test]
    fn absent_steps_copy_node_stall_recovery() {
        let source: AuthoredWorkflow = serde_json::from_value(serde_json::json!({"id":"demo","nodes":[{"id":"n1","kind":"agent","stallRecovery":{"stallThresholdSeconds":120}}]})).unwrap();
        let definition = WorkflowDefinition::materialize(source).unwrap();
        assert_eq!(definition.steps()[0].id.as_str(), "n1");
        assert_eq!(
            definition.steps()[0]
                .stall_recovery
                .as_ref()
                .unwrap()
                .stall_threshold_seconds,
            Some(120)
        );
    }
}
