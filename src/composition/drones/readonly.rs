//! Construction of locally confined plans for autonomous read-only roles.
use noko_orchestrator::{
    archetypes::{ArchetypeKind, Archetypes},
    caps::{
        Executor, LaunchDigest, LaunchInputs, ResolvedLaunchPlan, WorkflowOrigin, WorkspaceSnapshot,
    },
    ids::DroneId,
    resolver,
};
use noko_tasks::{TopicId, TopicSandboxCeiling};
use noko_workflow::{instance::Backend, model::ResolvedAutonomousPool};
use std::{fmt::Write, path::PathBuf};

/// The autonomous roles that are permitted to inspect, but not modify, a workspace.
#[derive(Clone, Copy)]
pub enum ReadonlyRole {
    Reviewer,
    Discovery,
}

/// Resolve a role's explicitly configured local ACP backend and bind a read-only plan.
/// Missing routes fail closed until the caller supplies a trusted default.
pub fn plan(
    role: ReadonlyRole,
    pool: &ResolvedAutonomousPool,
    drone_id: DroneId,
    topic: TopicId,
    workspace: PathBuf,
    ceiling: TopicSandboxCeiling,
    prompt: String,
) -> Result<ResolvedLaunchPlan, String> {
    let role_name = match role {
        ReadonlyRole::Reviewer => "reviewer",
        ReadonlyRole::Discovery => "discovery",
    };
    let route = pool
        .role_routing
        .get(role_name)
        .ok_or("role route unavailable")?;
    if route.node.as_deref().is_some_and(|node| node != "local") {
        return Err("remote read-only role is unsupported".into());
    }
    if ceiling.allowed_executables.is_some() || !ceiling.denied_executables.is_empty() {
        return Err("executable restrictions cannot be enforced".into());
    }
    let backend = match route.harness.as_deref() {
        Some("codex") => Backend::CodexAgent,
        Some("claude-code") => Backend::ClaudeCodeAgent,
        Some("cursor-acp") => Backend::CursorCliAgent,
        Some("kiro-acp") => Backend::KiroAcpAgent,
        Some("muse-acp") => Backend::MuseAcpAgent,
        Some("opencode-acp") => Backend::OpenCodeAcpAgent,
        Some("pi-rpc") => Backend::PiRpcAgent,
        _ => return Err("unsupported or missing ACP harness".into()),
    };
    let model = route
        .model
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .ok_or("role model unavailable")?;
    let bound = Archetypes::load()?.bind(ArchetypeKind::ReadonlyQa, backend, model)?;
    resolver::validate_bound_definition(&bound.definition)?;
    let caps = resolver::derive_caps(&bound.definition);
    if caps.is_mutating() {
        return Err("read-only role resolved to mutating workflow".into());
    }
    let bytes = super::sorted_json_bytes(&bound.definition).map_err(|e| e.to_string())?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut sha = String::with_capacity(64);
    for byte in hash.as_ref() {
        write!(&mut sha, "{byte:02x}").map_err(|e| e.to_string())?;
    }
    let workspace = WorkspaceSnapshot::Local {
        root: workspace.canonicalize().map_err(|e| e.to_string())?,
    };
    let executor = Executor::Local;
    let params = serde_json::json!({"prompt": prompt});
    let digest = LaunchDigest::compute(&LaunchInputs {
        payloads: bound.payloads.clone(),
        workflow_sha256: sha.clone(),
        params: params.clone(),
        workspace_snapshot: workspace.clone(),
        executor: executor.clone(),
        effective_policy: ceiling.clone(),
    })
    .map_err(|e| e.to_string())?;
    Ok(ResolvedLaunchPlan {
        drone_id,
        attempt: 1_u64
            .try_into()
            .map_err(|e: noko_orchestrator::ids::InvalidId| e.to_string())?,
        topic,
        origin: WorkflowOrigin::Archetype,
        definition: bound.definition,
        payloads: bound.payloads,
        definition_sha256: sha,
        params,
        caps,
        static_valid: true,
        policy_satisfied: true,
        effective_policy: ceiling,
        workspace,
        executor,
        previous_outputs: Vec::new(),
        digest,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_workflow::model::AutonomousRoleRoute;

    #[test]
    fn role_routes_are_required_and_remote_routes_are_rejected() {
        let pool = noko_workflow::model::resolve_autonomous_pool(None, None, None).unwrap();
        let topic = TopicId::parse("topic:readonly").unwrap();
        let drone = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
        let root = tempfile::tempdir().unwrap();
        let ceiling = TopicSandboxCeiling::default();
        assert!(
            plan(
                ReadonlyRole::Discovery,
                &pool,
                drone,
                topic.clone(),
                root.path().into(),
                ceiling.clone(),
                String::new()
            )
            .is_err()
        );
        let mut remote = pool;
        remote.role_routing.insert(
            "reviewer".into(),
            AutonomousRoleRoute {
                node: Some("elsewhere".into()),
                harness: None,
                model: None,
            },
        );
        assert!(
            plan(
                ReadonlyRole::Reviewer,
                &remote,
                drone,
                topic,
                root.path().into(),
                ceiling,
                String::new()
            )
            .is_err()
        );
    }

    #[test]
    fn explicit_local_route_resolves_readonly_discovery() {
        let mut pool = noko_workflow::model::resolve_autonomous_pool(None, None, None).unwrap();
        pool.role_routing.insert(
            "discovery".into(),
            AutonomousRoleRoute {
                node: Some("local".into()),
                harness: Some("codex".into()),
                model: Some("synthetic-model".into()),
            },
        );
        let root = tempfile::tempdir().unwrap();
        let plan = plan(
            ReadonlyRole::Discovery,
            &pool,
            "018f0000-0000-7000-8000-000000000001".parse().unwrap(),
            TopicId::parse("topic:readonly").unwrap(),
            root.path().into(),
            TopicSandboxCeiling::default(),
            "inspect".into(),
        )
        .unwrap();
        assert!(!plan.caps.is_mutating());
        assert!(matches!(plan.executor, Executor::Local));
        assert_eq!(plan.params["prompt"], "inspect");
    }
}
