//! Resolve workflow origins and derive conservative launch capabilities.
use crate::{
    archetypes::{Archetypes, RouteDecision},
    caps::{WorkflowCaps, WorkflowOrigin},
    launcher::WorkflowCatalogPort,
};
use noko_tasks::{PluginTier, TopicConfig, TopicSandboxCeiling};
use noko_workflow::instance::sandbox::{Backend, Container, Network, Sandbox};
use serde_json::Value;

pub struct ResolveRequest<'a> {
    pub topic: TopicConfig,
    pub workflow_hint: Option<String>,
    pub route: Option<RouteDecision>,
    pub persona_allow_generation: bool,
    pub catalog: &'a dyn WorkflowCatalogPort,
    pub generated: Option<Value>,
}
#[derive(Debug, Clone)]
pub struct ResolvedDroneWorkflow {
    pub origin: WorkflowOrigin,
    pub definition: Value,
    pub sha256: String,
    pub caps: WorkflowCaps,
}
fn checked(definition: Value, origin: WorkflowOrigin) -> Result<ResolvedDroneWorkflow, String> {
    let bytes = canonical_definition_bytes(&definition).map_err(|e| e.to_string())?;
    crate::archetypes::validate_definition(&bytes).map_err(|e| format!("invalid workflow: {e}"))?;
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    use std::fmt::Write;
    let mut sha256 = String::with_capacity(64);
    for byte in digest.as_ref() {
        let _ = write!(sha256, "{byte:02x}");
    }
    let caps = derive_caps(&definition);
    Ok(ResolvedDroneWorkflow {
        origin,
        definition,
        sha256,
        caps,
    })
}
pub(crate) fn canonical_definition_bytes(definition: &Value) -> Result<Vec<u8>, serde_json::Error> {
    let mut definition = definition.clone();
    definition.sort_all_objects();
    serde_json::to_vec(&definition)
}
/// Validate a fully bound workflow before constructing a launch plan.
pub fn validate_bound_definition(definition: &Value) -> Result<(), String> {
    let bytes = serde_json::to_vec(definition).map_err(|error| error.to_string())?;
    crate::archetypes::validate_definition(&bytes)
        .map_err(|error| format!("invalid workflow: {error}"))
}
pub fn resolve(request: ResolveRequest<'_>) -> Result<ResolvedDroneWorkflow, String> {
    let mut ids = Vec::new();
    if let Some(hint) = request
        .workflow_hint
        .or_else(|| request.route.as_ref().and_then(|r| r.workflow_hint.clone()))
    {
        return request
            .catalog
            .load(&hint)
            .ok_or_else(|| format!("workflow hint could not be resolved: {hint}"))
            .and_then(|(definition, _)| checked(definition, WorkflowOrigin::Registered));
    }
    ids.extend(request.topic.preferred_workflows.iter().cloned());
    let mut catalog = request.catalog.list();
    catalog.sort_by(|a, b| a.workflow_id.cmp(&b.workflow_id));
    ids.extend(
        catalog
            .into_iter()
            .filter(|entry| {
                entry
                    .tags
                    .iter()
                    .any(|tag| request.topic.delegatable_tags.contains(tag))
            })
            .map(|entry| entry.workflow_id),
    );
    for id in ids {
        if let Some((definition, _)) = request.catalog.load(&id) {
            return checked(definition, WorkflowOrigin::Registered);
        }
    }
    if let Some(kind) = request.route.as_ref().and_then(|r| r.archetype) {
        return checked(
            Archetypes::load()?.get(kind).clone(),
            WorkflowOrigin::Archetype,
        );
    }
    if request.persona_allow_generation
        && request.route.as_ref().is_some_and(|r| r.generate)
        && let Some(definition) = request.generated
    {
        return checked(definition, WorkflowOrigin::Generated);
    }
    Err("no eligible workflow".into())
}
/// Determine capabilities from the definition itself; claims about capabilities are ignored.
/// Plugin tier inference from executable names is advisory and can miss wrappers;
/// sandbox enforcement, not this heuristic, is the security boundary.
#[must_use]
pub fn derive_caps(definition: &Value) -> WorkflowCaps {
    let mut result = WorkflowCaps::default();
    let Some(nodes) = definition.get("nodes").and_then(Value::as_array) else {
        return WorkflowCaps {
            writes_workspace: true,
            runs_mutating_command: true,
            mutating_plugin: true,
        };
    };
    // Registry definitions may be referenced by steps even when absent from `nodes`.
    let registry = definition.get("nodeRegistry").and_then(Value::as_array);
    if definition.get("nodeRegistry").is_some() && registry.is_none() {
        return WorkflowCaps {
            writes_workspace: true,
            runs_mutating_command: true,
            mutating_plugin: true,
        };
    }
    // Execution overrides require resolving the full effective launch configuration.
    let has_execution_override = |value: &Value| {
        [
            "agentSandbox",
            "sandbox",
            "command",
            "agentToolPolicy",
            "toolPolicy",
            "nodeType",
        ]
        .iter()
        .any(|key| value.get(key).is_some())
    };
    if definition
        .get("defaults")
        .is_some_and(has_execution_override)
        || definition
            .get("steps")
            .and_then(Value::as_array)
            .is_some_and(|steps| steps.iter().any(has_execution_override))
    {
        return WorkflowCaps {
            writes_workspace: true,
            runs_mutating_command: true,
            mutating_plugin: true,
        };
    }
    for node in nodes.iter().chain(registry.into_iter().flatten()) {
        let kind = node.get("kind").and_then(Value::as_str).unwrap_or("");
        let sandbox = node.get("sandbox");
        let safe_container = |container: &Container| {
            container.network_policy == Network::Denied
                && container.mounts.iter().all(|mount| mount.read_only)
        };
        let node_container_safe = node.get("container").is_none_or(|value| {
            serde_json::from_value::<Container>(value.clone())
                .is_ok_and(|container| safe_container(&container))
        });
        let sandbox_read_only = sandbox
            .and_then(|value| serde_json::from_value::<Sandbox>(value.clone()).ok())
            .is_some_and(|s| {
                matches!(
                    s.backend,
                    Backend::Container | Backend::Seatbelt | Backend::Bubblewrap
                ) && s.validate().is_ok()
                    && s.network_policy == Network::Denied
                    && s.write_paths.is_empty()
                    && s.credentials.is_empty()
                    && s.credential_paths.is_empty()
                    && s.credential_environment.is_empty()
                    && match s.container.as_ref() {
                        Some(container) => safe_container(container),
                        None => s.backend != Backend::Container,
                    }
            });
        // A read-only agent sandbox alone does not constrain backend default tools
        // or extra CLI arguments. Match the runner's read-only admission rule.
        let safe_tool_policy = node
            .get("agentToolPolicy")
            .and_then(|value| {
                serde_json::from_value::<noko_workflow::model::AgentToolPolicy>(value.clone()).ok()
            })
            .is_some_and(|policy| {
                matches!(
                    policy.preset,
                    Some(
                        noko_workflow::model::ToolPreset::None
                            | noko_workflow::model::ToolPreset::WebSearch
                            | noko_workflow::model::ToolPreset::ShellReadonly
                    )
                ) && policy.mode != Some(noko_workflow::model::ToolMode::BackendDefault)
                    && policy.additional_arguments.is_empty()
                    && policy.codex_arguments.is_empty()
                    && policy.claude_arguments.is_empty()
                    && policy.cursor_arguments.is_empty()
                    && policy.antigravity_arguments.is_empty()
            });
        let agent_read_only = node.get("agentSandbox").and_then(Value::as_str) == Some("read-only")
            && kind == "agent"
            && safe_tool_policy;
        let read_only = node_container_safe
            && if sandbox.is_some() {
                sandbox_read_only && (kind != "agent" || agent_read_only)
            } else {
                agent_read_only
            };
        if !read_only {
            result.writes_workspace = true;
        }
        match kind {
            "agent" | "projection" | "sleep" => {}
            "command" | "shell" | "container" => {
                if !read_only {
                    result.runs_mutating_command = true;
                }
                let binary = node
                    .get("command")
                    .and_then(|c| {
                        c.as_str().or_else(|| {
                            c.get("executable")
                                .or_else(|| c.get("scriptPath"))
                                .and_then(Value::as_str)
                        })
                    })
                    .unwrap_or("");
                let program = binary
                    .split_whitespace()
                    .next()
                    .unwrap_or("")
                    .rsplit('/')
                    .next()
                    .unwrap_or("");
                if program.starts_with("noko-")
                    && !matches!(program.rsplit('-').next(), Some("reader" | "read"))
                {
                    result.mutating_plugin = true;
                }
            }
            "plugin" | "addon" => {
                let plugin = node
                    .get("plugin")
                    .or_else(|| node.get("addon"))
                    .unwrap_or(node);
                // A workflow's own claimed tier is untrusted; only a host manifest
                // could authorize a lower tier. In its absence, use binary suffixes.
                let name = plugin
                    .get("binary")
                    .or_else(|| plugin.get("pluginId"))
                    .or_else(|| plugin.get("name"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let read = matches!(name.rsplit('-').next(), Some("reader" | "read"));
                if !read {
                    result.mutating_plugin = true;
                }
            }
            _ => {
                result.writes_workspace = true;
                result.runs_mutating_command = true;
                result.mutating_plugin = true;
            }
        }
    }
    result
}
fn rank(t: PluginTier) -> u8 {
    match t {
        PluginTier::Read => 0,
        PluginTier::Write => 1,
        PluginTier::Admin => 2,
    }
}
#[cfg(feature = "formal-hooks")]
#[doc(hidden)]
pub mod formal_hooks {
    pub fn tier_rank(tier: noko_tasks::PluginTier) -> u8 {
        super::rank(tier)
    }
}
/// Intersect all allow lists and union all deny lists; denied entries are removed.
#[must_use]
pub fn effective_policy(
    topic: &TopicSandboxCeiling,
    workflow: &TopicSandboxCeiling,
    host: &TopicSandboxCeiling,
) -> TopicSandboxCeiling {
    let policies = [topic, workflow, host];
    let mut denied = Vec::new();
    let mut allowed: Option<Vec<String>> = None;
    let mut max_tier: Option<PluginTier> = None;
    for p in policies {
        for item in &p.denied_executables {
            if !denied.contains(item) {
                denied.push(item.clone());
            }
        }
        if let Some(items) = &p.allowed_executables {
            allowed = Some(match allowed {
                Some(existing) => existing.into_iter().filter(|v| items.contains(v)).collect(),
                None => items.clone(),
            });
        }
        if let Some(t) = p.max_tier
            && max_tier.is_none_or(|old| rank(t) < rank(old))
        {
            max_tier = Some(t);
        }
    }
    if let Some(items) = &mut allowed {
        items.retain(|v| !denied.contains(v));
    }
    TopicSandboxCeiling {
        allowed_executables: allowed,
        denied_executables: denied,
        max_tier,
    }
}

#[cfg(test)]
mod canonical_definition_tests {
    #[test]
    fn nested_definition_digest_uses_feature_off_order() {
        let definition: serde_json::Value =
            serde_json::from_str(r#"{"z":0,"a":{"z":2,"a":1}}"#).unwrap();
        let bytes = super::canonical_definition_bytes(&definition).unwrap();
        assert_eq!(bytes, br#"{"a":{"a":1,"z":2},"z":0}"#);
        let hash = ring::digest::digest(&ring::digest::SHA256, &bytes);
        let actual: String = hash
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        assert_eq!(
            actual,
            "46d53c4304435e89baf03454d66a45c7f4114424fdada811fb91bb68d1bfd12c"
        );
    }
}
