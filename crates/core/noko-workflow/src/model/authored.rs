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

/// Opt-in supervision policy for a serve-managed workflow instance.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MonitorInstanceConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_monitor_interval_seconds")]
    pub interval_seconds: u64,
    #[serde(default = "default_monitor_max_restarts")]
    pub max_instance_restarts: u32,
}

const fn default_monitor_interval_seconds() -> u64 {
    900
}
const fn default_monitor_max_restarts() -> u32 {
    3
}

impl Default for MonitorInstanceConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            interval_seconds: default_monitor_interval_seconds(),
            max_instance_restarts: default_monitor_max_restarts(),
        }
    }
}

/// Optional node or step overrides for monitor supervision.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MonitorInstanceOverride {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval_seconds: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_instance_restarts: Option<u32>,
}

/// Resolve node and step fields over workflow defaults.
#[must_use]
pub fn resolve_monitor_instance(
    defaults: Option<&MonitorInstanceConfig>,
    node: Option<&MonitorInstanceOverride>,
    step: Option<&MonitorInstanceOverride>,
) -> MonitorInstanceConfig {
    let base = defaults.cloned().unwrap_or_default();
    let layers = [step, node];
    MonitorInstanceConfig {
        enabled: layers
            .iter()
            .flatten()
            .find_map(|p| p.enabled)
            .unwrap_or(base.enabled),
        interval_seconds: layers
            .iter()
            .flatten()
            .find_map(|p| p.interval_seconds)
            .unwrap_or(base.interval_seconds),
        max_instance_restarts: layers
            .iter()
            .flatten()
            .find_map(|p| p.max_instance_restarts)
            .unwrap_or(base.max_instance_restarts),
    }
}

/// Workflow-level inherited defaults.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkflowDefaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub autonomous_pool: Option<super::AutonomousPoolConfig>,
    #[serde(flatten, with = "super::autonomous_pool::flattened_task")]
    pub autonomous_task: super::AutonomousTaskConfig,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stall_recovery: Option<StallRecoveryPolicy>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub monitor_instance: Option<MonitorInstanceConfig>,
    #[serde(flatten)]
    pub attributes: serde_json::Map<String, Value>,
}

/// Minimal authored node reference. Node-specific data is retained for later validation.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeRef {
    pub autonomous_task: super::AutonomousTaskConfig,
    pub id: NodeId,
    pub kind: NodeKind,
    pub stall_recovery: Option<StallRecoveryPolicy>,
    pub monitor_instance: Option<MonitorInstanceOverride>,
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
        if let Value::Object(fields) =
            serde_json::to_value(&self.autonomous_task).map_err(S::Error::custom)?
        {
            for (key, value) in fields {
                if !value.is_null() {
                    object.insert(key, value);
                }
            }
        }
        if let Some(stall) = &self.stall_recovery {
            object.insert(
                "stallRecovery".into(),
                serde_json::to_value(stall).map_err(S::Error::custom)?,
            );
        }
        if let Some(monitor) = &self.monitor_instance {
            object.insert(
                "monitorInstance".into(),
                serde_json::to_value(monitor).map_err(S::Error::custom)?,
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
            #[serde(
                flatten,
                deserialize_with = "super::autonomous_pool::flattened_task::deserialize"
            )]
            autonomous_task: super::AutonomousTaskConfig,
            #[serde(flatten)]
            kind: NodeKind,
            #[serde(default)]
            stall_recovery: Option<StallRecoveryPolicy>,
            #[serde(default)]
            monitor_instance: Option<MonitorInstanceOverride>,
        }
        let mut value = Value::deserialize(deserializer)?;
        let object = value
            .as_object_mut()
            .ok_or_else(|| D::Error::custom("node must be an object"))?;
        // Node roles are accepted by Riela but do not select a step role.
        object.remove("role");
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
            autonomous_task: wire.autonomous_task,
            kind: wire.kind,
            stall_recovery: wire.stall_recovery,
            monitor_instance: wire.monitor_instance,
        })
    }
}

/// Role assigned to an authored workflow step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum NodeRole {
    Manager,
    Worker,
}

impl NodeRole {
    /// Upstream prompt variable value for this role.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Manager => "manager",
            Self::Worker => "worker",
        }
    }
}

/// An authored step and its referenced node.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StepRef {
    #[serde(flatten, with = "super::autonomous_pool::flattened_task")]
    pub autonomous_task: super::AutonomousTaskConfig,
    pub id: StepId,
    pub node_id: NodeId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<NodeRole>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stall_recovery: Option<StallRecoveryPolicy>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub monitor_instance: Option<MonitorInstanceOverride>,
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
    pub tags: Vec<String>,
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
    /// Resolve the authored loop allowance, defaulting to the existing zero allowance.
    #[must_use]
    pub fn effective_loop_limit(&self) -> u64 {
        self.authored
            .attributes
            .get("maxLoopIterations")
            .or_else(|| self.authored.defaults.attributes.get("maxLoopIterations"))
            .and_then(serde_json::Value::as_u64)
            .unwrap_or(0)
    }

    /// Materialize a resolved workflow, synthesizing a step for each node if omitted.
    pub fn materialize(mut authored: AuthoredWorkflow) -> Result<Self, MaterializeError> {
        super::upstream_stall::apply(&mut authored);
        if let Some(value) = authored.defaults.attributes.get("nodeTimeoutMs").cloned() {
            authored
                .defaults
                .attributes
                .entry("timeoutMs")
                .or_insert(value);
        }
        if let Some(value) = authored
            .defaults
            .attributes
            .get("maxLoopIterations")
            .cloned()
        {
            authored
                .attributes
                .entry("maxLoopIterations")
                .or_insert(value);
        }
        for node in &mut authored.nodes {
            if let Some(registry) = authored
                .node_registry
                .iter()
                .find(|registry| registry.id == node.id)
            {
                node.autonomous_task = super::resolve_autonomous_task(
                    Some(&registry.autonomous_task),
                    Some(&node.autonomous_task),
                    None,
                );
                node.monitor_instance = crate::inherit::merge_monitor(
                    registry.monitor_instance.clone(),
                    node.monitor_instance.clone(),
                );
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
                        autonomous_task: node.autonomous_task.clone(),
                        id: StepId::new(node.id.as_str())?,
                        node_id: node.id.clone(),
                        role: None,
                        stall_recovery: node.stall_recovery.clone(),
                        monitor_instance: node.monitor_instance.clone(),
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
    fn step_role_decodes_upstream_values() {
        for (value, expected) in [("manager", NodeRole::Manager), ("worker", NodeRole::Worker)] {
            let step: StepRef =
                serde_json::from_value(serde_json::json!({"id":"s","nodeId":"n","role":value}))
                    .unwrap();
            assert_eq!(step.role, Some(expected));
            assert!(!step.attributes.contains_key("role"));
        }
        assert!(
            serde_json::from_value::<StepRef>(
                serde_json::json!({"id":"s","nodeId":"n","role":"reviewGate"})
            )
            .is_err()
        );
    }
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

#[cfg(test)]
mod monitor_boundary_tests {
    use super::*;

    #[test]
    fn monitor_fields_inherit_from_workflow_node_and_step() {
        let workflow: AuthoredWorkflow = serde_json::from_value(serde_json::json!({
            "id":"fixture",
            "defaults":{"monitorInstance":{"enabled":true,"intervalSeconds":45,"maxInstanceRestarts":4}},
            "nodes":[{"id":"node","kind":"projection","monitorInstance":{"intervalSeconds":12}}],
            "steps":[{"id":"step","nodeId":"node","monitorInstance":{"maxInstanceRestarts":1}}]
        })).unwrap();
        let policy = resolve_monitor_instance(
            workflow.defaults.monitor_instance.as_ref(),
            workflow.nodes[0].monitor_instance.as_ref(),
            workflow.steps.as_ref().unwrap()[0]
                .monitor_instance
                .as_ref(),
        );
        assert!(policy.enabled);
        assert_eq!(policy.interval_seconds, 12);
        assert_eq!(policy.max_instance_restarts, 1);
        assert!(crate::validate::validate_authored_typed(&workflow).is_ok());
    }

    #[test]
    fn monitor_rejects_zero_node_and_step_intervals() {
        for section in [
            serde_json::json!({"nodes":[{"id":"n","kind":"projection","monitorInstance":{"intervalSeconds":0}}]}),
            serde_json::json!({"steps":[{"id":"s","nodeId":"n","monitorInstance":{"intervalSeconds":0}}]}),
        ] {
            let mut value = serde_json::json!({"id":"fixture"});
            value
                .as_object_mut()
                .unwrap()
                .extend(section.as_object().unwrap().clone());
            let workflow: AuthoredWorkflow = serde_json::from_value(value).unwrap();
            assert!(crate::validate::validate_authored_typed(&workflow).is_err());
        }
    }
}
