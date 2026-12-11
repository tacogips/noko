//! Resolve per-topic autonomy configuration before starting any runtimes.
use noko_tasks::{TaskStore, TopicConfig};
use noko_workflow::model::{AutonomousPoolConfig, ResolvedAutonomousPool};

use crate::composition::Composition;

#[derive(Debug)]
pub(super) enum AdmissionError {
    Config(String),
    Store(String),
    AutonomyNotAvailable,
}

impl std::fmt::Display for AdmissionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AutonomyNotAvailable => write!(
                f,
                "AUTONOMY_NOT_AVAILABLE: autonomous pools are not available in this release"
            ),
            Self::Config(error) => write!(f, "autonomy configuration error: {error}"),
            Self::Store(error) => write!(f, "autonomy store error: {error}"),
        }
    }
}

pub(super) fn resolve(
    ctx: &Composition,
    host: Option<&AutonomousPoolConfig>,
    workflow: Option<&AutonomousPoolConfig>,
    request: Option<&AutonomousPoolConfig>,
) -> Result<Vec<(TopicConfig, ResolvedAutonomousPool)>, AdmissionError> {
    let path = ctx.app_root.join("tasks/tasks.sqlite");
    if !path.exists() {
        return Ok(Vec::new());
    }
    let tasks = noko_tasks::SqliteTaskStore::open(&path, ctx.clock())
        .map_err(|e| AdmissionError::Store(e.to_string()))?;
    resolve_topics(
        tasks
            .list_topics()
            .map_err(|e| AdmissionError::Store(e.to_string()))?,
        host,
        workflow,
        request,
    )
}

fn resolve_topics(
    topics: Vec<TopicConfig>,
    host: Option<&AutonomousPoolConfig>,
    workflow: Option<&AutonomousPoolConfig>,
    request: Option<&AutonomousPoolConfig>,
) -> Result<Vec<(TopicConfig, ResolvedAutonomousPool)>, AdmissionError> {
    let mut enabled = Vec::new();
    for topic in topics {
        let pool = noko_workflow::model::resolve_autonomous_pool_with_workflow(
            host,
            topic.autonomous_pool.as_ref(),
            workflow,
            request,
        )
        .map_err(|e| AdmissionError::Config(e.to_string()))?;
        if pool.enabled {
            for (role, route) in &pool.role_routing {
                if route.node.as_deref().is_some_and(|node| node != "local") {
                    return Err(AdmissionError::Config(format!(
                        "remote roleRouting target for role {role} in topic {}",
                        topic.id
                    )));
                }
            }
            enabled.push((topic, pool));
        }
    }
    Ok(enabled)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_tasks::{TopicId, TopicKind, TopicSandboxCeiling};
    use noko_workflow::model::AutonomousRoleRoute;

    fn topic() -> TopicConfig {
        TopicConfig {
            id: TopicId::new("topic:demo").unwrap(),
            kind: TopicKind::General,
            memory_id: "topic-demo".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: Some(AutonomousPoolConfig::default()),
        }
    }

    #[test]
    fn workflow_and_request_layers_change_resolved_pool() {
        let host = AutonomousPoolConfig {
            enabled: Some(true),
            max_slots: Some(8),
            ..Default::default()
        };
        let workflow = AutonomousPoolConfig {
            max_slots: Some(4),
            ..Default::default()
        };
        let request = AutonomousPoolConfig {
            max_slots: Some(2),
            ..Default::default()
        };
        let resolve = |workflow, request| {
            resolve_topics(vec![topic()], Some(&host), workflow, request).unwrap()[0]
                .1
                .max_slots
        };
        assert_eq!(resolve(None, None), 8);
        assert_eq!(resolve(Some(&workflow), None), 4);
        assert_eq!(resolve(Some(&workflow), Some(&request)), 2);
    }

    #[test]
    fn production_resolver_applies_workflow_and_request() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap();
        let app_root = root.join(".noko");
        noko_fsafe::ensure_private_dir(&app_root, &Default::default()).unwrap();
        let ctx = Composition {
            parity_overrides: Default::default(),
            env: Default::default(),
            home: root.clone(),
            cwd: root,
            app_root,
            executable: std::env::current_exe().unwrap(),
        };
        let store = crate::composition::stores::open_tasks(&ctx).unwrap();
        store.create_topic(topic()).unwrap();
        drop(store);
        let host = AutonomousPoolConfig {
            enabled: Some(true),
            max_slots: Some(8),
            ..Default::default()
        };
        let workflow = AutonomousPoolConfig {
            max_slots: Some(4),
            ..Default::default()
        };
        let request = AutonomousPoolConfig {
            max_slots: Some(2),
            ..Default::default()
        };
        assert_eq!(
            resolve(&ctx, Some(&host), None, None).unwrap()[0]
                .1
                .max_slots,
            8
        );
        assert_eq!(
            resolve(&ctx, Some(&host), Some(&workflow), None).unwrap()[0]
                .1
                .max_slots,
            4
        );
        assert_eq!(
            resolve(&ctx, Some(&host), Some(&workflow), Some(&request)).unwrap()[0]
                .1
                .max_slots,
            2
        );
    }

    #[test]
    fn remote_route_is_typed_config_error_before_returning_runtimes() {
        let host = AutonomousPoolConfig {
            enabled: Some(true),
            ..Default::default()
        };
        let mut remote = topic();
        remote.autonomous_pool.as_mut().unwrap().role_routing = Some(
            [(
                "worker".into(),
                AutonomousRoleRoute {
                    node: Some("remote-node".into()),
                    ..Default::default()
                },
            )]
            .into(),
        );
        assert!(matches!(
            resolve_topics(vec![topic(), remote], Some(&host), None, None),
            Err(AdmissionError::Config(_))
        ));
    }
}
