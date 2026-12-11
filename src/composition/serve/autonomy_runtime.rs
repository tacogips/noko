//! Temporary synthetic runtime wiring pending the production host adapters.
use super::autonomy_synthetic::SyntheticHost;
use crate::composition::{
    Composition,
    autonomy::{AutonomyRuntime, AutonomyRuntimeInputs, AutonomySandboxInputs},
};
use noko_orchestrator::{
    discovery::{DiscoveryConfig, DiscoveryState, ResolvedPoolDiscoveryPolicy},
    host::HostDispatchCoordinator,
};
use noko_sandbox::{HostPaths, NetworkPolicy, SandboxBackend, SandboxIpcProfile, SandboxPolicy};
use noko_tasks::{TaskStore, TopicConfig, TopicKind};
use noko_workflow::model::ResolvedAutonomousPool;
use std::{path::PathBuf, sync::Arc, time::Duration};

#[cfg(target_os = "macos")]
fn git_and_read_paths() -> Result<(PathBuf, Vec<PathBuf>), String> {
    let output = std::process::Command::new("/usr/bin/xcode-select")
        .arg("-p")
        .env_clear()
        .output()
        .map_err(|e| e.to_string())?;
    if !output.status.success() {
        return Err("cannot determine developer directory".into());
    }
    let text = std::str::from_utf8(&output.stdout).map_err(|e| e.to_string())?;
    let developer = PathBuf::from(text.trim());
    if !developer.is_absolute() {
        return Err("developer directory must be absolute".into());
    }
    Ok((developer.join("usr/bin/git"), vec![developer]))
}

#[cfg(not(target_os = "macos"))]
fn git_and_read_paths() -> Result<(PathBuf, Vec<PathBuf>), String> {
    Ok((PathBuf::from("/usr/bin/git"), Vec::new()))
}

pub(super) fn construct(
    ctx: &Composition,
    enabled: Vec<(TopicConfig, ResolvedAutonomousPool)>,
    store: Arc<noko_tasks::SqliteTaskStore>,
    coordinator: Option<HostDispatchCoordinator>,
    mut outboxes: std::collections::HashMap<
        noko_tasks::TopicId,
        Arc<noko_tasks::TopicOutbox<crate::composition::autonomy::AutonomyCompletion>>,
    >,
) -> Result<Vec<(AutonomyRuntime, noko_tasks::TopicId)>, String> {
    if enabled.is_empty() {
        return Ok(Vec::new());
    }
    let coordinator = coordinator.ok_or("bot host dispatch authority unavailable")?;
    let root = ctx.app_root.join("autonomy");
    noko_fsafe::ensure_private_dir(&root, &Default::default()).map_err(|e| e.to_string())?;
    let limit = enabled
        .iter()
        .filter_map(|(_, pool)| pool.global_token_budget)
        .min()
        .unwrap_or(1_000_000);
    let budget_path = root.join("budget.sqlite");
    let state = Arc::new(DiscoveryState::open(&budget_path, limit).map_err(|e| e.to_string())?);
    let (git, read_paths) = git_and_read_paths()?;
    let mut runtimes = Vec::new();
    for (topic, pool) in enabled {
        let repository = match &topic.kind {
            TopicKind::GitRepo { root_path, .. } => root_path.clone(),
            TopicKind::Project {
                root_path: Some(path),
            } => path.clone(),
            _ => ctx.cwd.clone(),
        }
        .canonicalize()
        .map_err(|e| e.to_string())?;
        let parent = store
            .find_topic_item(&topic.id)
            .map_err(|e| e.to_string())?
            .ok_or("enabled autonomy topic has no topic work item")?
            .id;
        let scratch = root.join(&topic.id.as_str()[6..]);
        noko_fsafe::ensure_private_dir(&scratch, &Default::default()).map_err(|e| e.to_string())?;
        let sandbox_state = scratch.join("state");
        noko_fsafe::ensure_private_dir(&sandbox_state, &Default::default())
            .map_err(|e| e.to_string())?;
        let host = Arc::new(SyntheticHost::new(repository.clone(), topic.id.clone()));
        let policy = SandboxPolicy {
            backend: if cfg!(target_os = "macos") {
                SandboxBackend::Seatbelt
            } else {
                SandboxBackend::Bubblewrap
            },
            ipc: SandboxIpcProfile::GeneralCommand,
            network: NetworkPolicy::Denied,
            working_dir: repository.clone(),
            read_paths: read_paths.clone(),
            write_paths: vec![repository.clone(), scratch.clone()],
            deny_write_paths: Vec::new(),
            credential_paths: Vec::new(),
            environment: [("PATH".into(), "/usr/bin:/bin".into())]
                .into_iter()
                .collect(),
        };
        let inputs = AutonomyRuntimeInputs {
            tasks: store.clone(),
            task_host: host.clone(),
            discovery_host: host,
            discovery_policy: Arc::new(ResolvedPoolDiscoveryPolicy::new(
                topic.id.clone(),
                pool.clone(),
                store.clone(),
                state.clone(),
                ctx.clock(),
            )),
            host_coordinator: coordinator.clone(),
            topic: topic.id.clone(),
            clock: ctx.clock(),
            repository,
            scratch,
            sandbox: AutonomySandboxInputs {
                git: git.clone(),
                test: "/usr/bin/true".into(),
                test_args: Vec::new(),
                policy,
                host: HostPaths {
                    app_root: ctx.app_root.clone(),
                    owner_home: ctx.home.clone(),
                    state_dir: sandbox_state,
                },
                timeout: Duration::from_secs(30),
            },
            budget_path: budget_path.clone(),
            session_token_budget: limit,
            dispatch_token_limit: limit,
            merge_token_limit: limit,
            lease_ttl_ms: 60_000,
            discovery_config: DiscoveryConfig {
                parent,
                repo_id: topic.id.to_string(),
                category: "code".into(),
                drone_id: "discovery".into(),
                max_attempts: 2,
                max_merge_failures: 2,
                max_cycles: pool.max_cycles.unwrap_or(1).min(u32::MAX as u64) as u32,
                cycle_token_limit: limit,
            },
            redactor: ctx.redactor(),
        };
        let outbox = outboxes
            .remove(&topic.id)
            .ok_or("topic outbox unavailable")?;
        let runtime =
            AutonomyRuntime::with_shared_state(inputs, state.clone())?.with_outbox(outbox);
        runtimes.push((runtime, topic.id));
    }
    Ok(runtimes)
}
