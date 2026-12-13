//! Resolve a metered autonomous worker's local launch plan.
//!
//! A plan is not dispatch authorization: the host must durably own the attempt,
//! obtain the appropriate approval, and launch it with the reserved token limit.
use std::{fmt::Write, path::PathBuf};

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

/// Construct a local worker plan for an already-created isolated worktree.
/// Unsupported or unmetered routes fail before an attempt can be accepted.
pub fn plan(
    pool: &ResolvedAutonomousPool,
    drone_id: DroneId,
    epoch: u64,
    topic: TopicId,
    workspace: WorkspaceSnapshot,
    ceiling: TopicSandboxCeiling,
    prompt: String,
) -> Result<ResolvedLaunchPlan, String> {
    let route = pool
        .role_routing
        .get("worker")
        .ok_or("worker role route unavailable")?;
    if route.node.as_deref().is_some_and(|node| node != "local") {
        return Err("remote worker role is unsupported".into());
    }
    // These are the only vendors for which the dispatcher currently applies
    // cumulative ACP usage metering. Do not admit an unmetered role.
    let backend = match route.harness.as_deref() {
        Some("cursor-acp") => Backend::CursorCliAgent,
        Some("kiro-acp") => Backend::KiroAcpAgent,
        Some("muse-acp") => Backend::MuseAcpAgent,
        Some("opencode-acp") => Backend::OpenCodeAcpAgent,
        _ => return Err("worker route does not support metered ACP".into()),
    };
    let model = route
        .model
        .as_deref()
        .filter(|m| !m.trim().is_empty())
        .ok_or("worker model unavailable")?;
    if ceiling.allowed_executables.is_some() || !ceiling.denied_executables.is_empty() {
        return Err("executable restrictions cannot be enforced".into());
    }
    let workspace = match workspace {
        WorkspaceSnapshot::Worktree {
            path,
            branch,
            base_commit,
        } => {
            if branch.is_empty() || base_commit.is_empty() {
                return Err("worktree branch and base commit are required".into());
            }
            let path: PathBuf = path.canonicalize().map_err(|e| e.to_string())?;
            if !path.is_dir() {
                return Err("worktree path is not a directory".into());
            }
            WorkspaceSnapshot::Worktree {
                path,
                branch,
                base_commit,
            }
        }
        _ => return Err("worker requires an isolated worktree".into()),
    };
    let attempt = epoch
        .try_into()
        .map_err(|e: noko_orchestrator::ids::InvalidId| e.to_string())?;
    let bound = Archetypes::load()?.bind(ArchetypeKind::CodeTask, backend, model)?;
    let caps = resolver::derive_caps(&bound.definition);
    if !caps.is_mutating() {
        return Err("worker archetype is not mutating".into());
    }
    let bytes = super::sorted_json_bytes(&bound.definition).map_err(|e| e.to_string())?;
    let hash = ring::digest::digest(&ring::digest::SHA256, &bytes);
    let mut sha = String::with_capacity(64);
    for byte in hash.as_ref() {
        write!(&mut sha, "{byte:02x}").map_err(|e| e.to_string())?;
    }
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
        attempt,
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

    fn pool(harness: &str) -> ResolvedAutonomousPool {
        let mut pool = noko_workflow::model::resolve_autonomous_pool(None, None, None).unwrap();
        pool.role_routing.insert(
            "worker".into(),
            AutonomousRoleRoute {
                node: Some("local".into()),
                harness: Some(harness.into()),
                model: Some("synthetic".into()),
            },
        );
        pool
    }
    fn workspace(root: &std::path::Path) -> WorkspaceSnapshot {
        WorkspaceSnapshot::Worktree {
            path: root.into(),
            branch: "test-worker".into(),
            base_commit: "abc".into(),
        }
    }
    #[test]
    fn worker_route_requires_metering_and_isolated_workspace() {
        let root = tempfile::tempdir().unwrap();
        let drone = "018f0000-0000-7000-8000-000000000001".parse().unwrap();
        let topic = TopicId::parse("topic:worker").unwrap();
        let ceiling = TopicSandboxCeiling::default();
        let make = |harness, workspace| {
            plan(
                &pool(harness),
                drone,
                7,
                topic.clone(),
                workspace,
                ceiling.clone(),
                "task".into(),
            )
        };
        assert!(make("codex", workspace(root.path())).is_err());
        assert!(
            make(
                "cursor-acp",
                WorkspaceSnapshot::Local {
                    root: root.path().into()
                }
            )
            .is_err()
        );
        let plan = make("cursor-acp", workspace(root.path())).unwrap();
        assert!(plan.caps.is_mutating());
        assert_eq!(plan.params["prompt"], "task");
        assert_eq!(plan.attempt, 7_u64.try_into().unwrap());
        assert!(matches!(plan.workspace, WorkspaceSnapshot::Worktree { .. }));
    }
}
