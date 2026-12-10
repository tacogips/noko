//! Shared admission and runtime checks for local fanout publication.

use noko_workflow::fanout::{FanoutDeclaration, FanoutWriteOwnershipMode, normalized_write_paths};
use serde::{Deserialize, Serialize};

/// The admitted write policy and its normalized ownership paths.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct WriteAdmission {
    pub mode: Option<FanoutWriteOwnershipMode>,
    pub paths: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct FanoutAdmissionError(pub &'static str);

pub(crate) fn admit_fanout_writes(
    decl: &FanoutDeclaration,
    read_only_chain: bool,
) -> Result<WriteAdmission, FanoutAdmissionError> {
    let mut admission = WriteAdmission {
        mode: None,
        paths: Vec::new(),
    };
    if let Some(ownership) = &decl.write_ownership {
        admission.mode = Some(ownership.mode);
        match ownership.mode {
            FanoutWriteOwnershipMode::ReadOnly if !read_only_chain => {
                return Err(FanoutAdmissionError("write_ownership_read_only_violated"));
            }
            FanoutWriteOwnershipMode::DisjointPaths => {
                admission.paths = normalized_write_paths(ownership)
                    .map_err(|_| FanoutAdmissionError("invalid_write_ownership_paths"))?;
            }
            FanoutWriteOwnershipMode::IsolatedWorkspace => {
                return Err(FanoutAdmissionError("isolated_workspace_unsupported"));
            }
            _ => {}
        }
    } else if decl.concurrency.is_some_and(|limit| limit > 1) && !read_only_chain {
        return Err(FanoutAdmissionError("concurrency_requires_read_only"));
    }
    Ok(admission)
}

pub(crate) fn unsupported_local_fanout(
    decl: &FanoutDeclaration,
    read_only: bool,
) -> Option<&'static str> {
    admit_fanout_writes(decl, read_only)
        .err()
        .map(|error| error.0)
}

fn read_only_tool_policy(policy: &noko_workflow::model::AgentToolPolicy) -> bool {
    matches!(
        policy.preset,
        Some(
            noko_workflow::model::ToolPreset::None
                | noko_workflow::model::ToolPreset::WebSearch
                | noko_workflow::model::ToolPreset::ShellReadonly
        )
    )
}

/// Message suffix naming the missing proof, only for a rejection that the
/// missing proof caused.
pub(crate) fn read_only_detail(reason: &str, proof: &Result<(), ReadOnlyViolation>) -> String {
    match proof {
        Err(violation)
            if matches!(
                reason,
                "write_ownership_read_only_violated" | "concurrency_requires_read_only"
            ) =>
        {
            format!(" ({violation})")
        }
        _ => String::new(),
    }
}

/// The first node of a branch chain that cannot be proven read-only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ReadOnlyViolation {
    pub step: String,
    pub node: String,
    pub missing: &'static str,
}

impl std::fmt::Display for ReadOnlyViolation {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "step '{}' (node '{}') lacks a read-only proof: {}",
            self.step, self.node, self.missing
        )
    }
}

/// Conservatively verify every reachable node before the join against effective metadata.
pub(crate) fn read_only_chain(
    workflow: &noko_workflow::validate::ValidatedWorkflow,
    payloads: &noko_workflow::validate::NodePayloads,
    entry: &noko_workflow::model::StepId,
    join: Option<&noko_workflow::model::StepId>,
) -> Result<(), ReadOnlyViolation> {
    use noko_workflow::model::{NodeKind, TransitionTarget};
    let authored = workflow.definition.authored();
    let mut pending = vec![entry.clone()];
    let mut seen = std::collections::BTreeSet::new();
    while let Some(id) = pending.pop() {
        if Some(&id) == join || !seen.insert(id.clone()) {
            continue;
        }
        let violation = |node: &str, missing| ReadOnlyViolation {
            step: id.to_string(),
            node: node.to_owned(),
            missing,
        };
        let Some(step) = workflow.steps.iter().find(|step| step.step.id == id) else {
            return Err(violation("unknown", "the step is not part of the workflow"));
        };
        let node_id = step.step.node_id.to_string();
        let missing = |missing| violation(&node_id, missing);
        let Some(node) = authored
            .nodes
            .iter()
            .chain(&authored.node_registry)
            .find(|node| node.id == step.step.node_id)
        else {
            return Err(missing("the node declaration is absent"));
        };
        // The proof reads the payload that dispatch binds the agent route from.
        let payload = payloads.get(&node.id);
        let proven: std::borrow::Cow<'_, serde_json::Value> = match &node.kind {
            NodeKind::Agent(agent) => payload.map_or_else(
                || std::borrow::Cow::Owned(serde_json::Value::Object(agent.attributes.clone())),
                std::borrow::Cow::Borrowed,
            ),
            // A nodeFile payload was resolved inside the bundle root.
            NodeKind::Registry(reference)
                if reference.node_file.is_some()
                    && reference.node_ref.is_none()
                    && reference.plugin.is_none() =>
            {
                let Some(payload) = payload else {
                    return Err(missing("the nodeFile payload was not resolved"));
                };
                let default = noko_workflow::agent_node::default_backend(&authored.defaults);
                if noko_workflow::agent_node::payload_node_type(payload, default) != Some("agent") {
                    return Err(missing("the nodeFile payload is not an agent node"));
                }
                std::borrow::Cow::Borrowed(payload)
            }
            NodeKind::Registry(_) => {
                return Err(missing(
                    "a nodeRef or registry declaration is not an inline or nodeFile agent node",
                ));
            }
            _ => return Err(missing("only agent nodes can declare a read-only sandbox")),
        };
        let effective = |key: &str| {
            step.step
                .attributes
                .get(key)
                .or_else(|| proven.get(key))
                .or_else(|| authored.defaults.attributes.get(key))
        };
        if effective("agentSandbox").and_then(serde_json::Value::as_str) != Some("read-only") {
            return Err(missing("agentSandbox is not \"read-only\""));
        }
        // Unknown tool arguments or backend defaults can grant write access even
        // when the agent sandbox declaration itself is read-only.
        let Some(policy) = effective("agentToolPolicy").and_then(|value| {
            serde_json::from_value::<noko_workflow::model::AgentToolPolicy>(value.clone()).ok()
        }) else {
            return Err(missing("agentToolPolicy is absent or invalid"));
        };
        if !read_only_tool_policy(&policy) {
            return Err(missing(
                "agentToolPolicy.preset is not none, web-search or shell-readonly",
            ));
        }
        if policy.mode == Some(noko_workflow::model::ToolMode::BackendDefault) {
            return Err(missing("agentToolPolicy.mode is backend-default"));
        }
        if !policy.additional_arguments.is_empty()
            || !policy.codex_arguments.is_empty()
            || !policy.claude_arguments.is_empty()
            || !policy.cursor_arguments.is_empty()
            || !policy.antigravity_arguments.is_empty()
        {
            return Err(missing("agentToolPolicy passes extra backend arguments"));
        }
        if let Some(value) = effective("sandbox") {
            let Ok(sandbox) =
                serde_json::from_value::<noko_workflow::instance::sandbox::Sandbox>(value.clone())
            else {
                return Err(missing("the sandbox declaration is invalid"));
            };
            if sandbox.network_policy != noko_workflow::instance::sandbox::Network::Denied
                || !sandbox.write_paths.is_empty()
                || sandbox
                    .container
                    .as_ref()
                    .is_some_and(|container| container.mounts.iter().any(|mount| !mount.read_only))
            {
                return Err(missing(
                    "the sandbox allows network access, write paths or writable mounts",
                ));
            }
        }
        let mut outgoing = false;
        for transition in workflow
            .definition
            .transitions()
            .iter()
            .filter(|edge| edge.from_step_id == id)
        {
            outgoing = true;
            match &transition.target {
                TransitionTarget::Local { to_step_id, .. } => pending.push(to_step_id.clone()),
                _ => return Err(missing("a transition leaves the local branch chain")),
            }
        }
        if !outgoing && join.is_some() {
            return Err(missing("the branch chain ends before its join"));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn read_only_presets_are_admitted() {
        use noko_workflow::model::{AgentToolPolicy, ToolPreset};
        for preset in [
            ToolPreset::None,
            ToolPreset::WebSearch,
            ToolPreset::ShellReadonly,
        ] {
            assert!(super::read_only_tool_policy(&AgentToolPolicy {
                preset: Some(preset),
                ..Default::default()
            }));
        }
        assert!(!super::read_only_tool_policy(&AgentToolPolicy::default()));
    }

    use super::*;
    use noko_workflow::fanout::FanoutWriteOwnership;

    fn declaration(mode: Option<FanoutWriteOwnershipMode>) -> FanoutDeclaration {
        FanoutDeclaration {
            concurrency: Some(2),
            write_ownership: mode.map(|mode| FanoutWriteOwnership {
                mode,
                paths: vec!["z".into(), "a//b".into()],
                directories: vec![],
            }),
            ..Default::default()
        }
    }

    #[test]
    fn absent_policy_requires_read_only_for_concurrent_fanout() {
        assert_eq!(
            admit_fanout_writes(&declaration(None), false)
                .unwrap_err()
                .0,
            "concurrency_requires_read_only"
        );
        assert!(admit_fanout_writes(&declaration(None), true).is_ok());
        let mut sequential = declaration(None);
        sequential.concurrency = Some(1);
        assert!(admit_fanout_writes(&sequential, false).is_ok());
    }

    #[test]
    fn read_only_policy_requires_read_only_chain() {
        use FanoutWriteOwnershipMode::ReadOnly;
        assert_eq!(
            admit_fanout_writes(&declaration(Some(ReadOnly)), false)
                .unwrap_err()
                .0,
            "write_ownership_read_only_violated"
        );
        assert!(admit_fanout_writes(&declaration(Some(ReadOnly)), true).is_ok());
    }

    #[test]
    fn disjoint_paths_allow_concurrent_writers_and_normalize_paths() {
        use FanoutWriteOwnershipMode::DisjointPaths;
        assert_eq!(
            admit_fanout_writes(&declaration(Some(DisjointPaths)), false)
                .unwrap()
                .paths,
            ["a/b", "z"]
        );
    }

    #[test]
    fn shared_workspace_allows_concurrent_writers() {
        use FanoutWriteOwnershipMode::SharedWorkspace;
        assert!(admit_fanout_writes(&declaration(Some(SharedWorkspace)), false).is_ok());
    }

    #[test]
    fn isolated_workspace_is_unsupported() {
        use FanoutWriteOwnershipMode::IsolatedWorkspace;
        assert_eq!(
            admit_fanout_writes(&declaration(Some(IsolatedWorkspace)), false)
                .unwrap_err()
                .0,
            "isolated_workspace_unsupported"
        );
    }
}
