use noko_orchestrator::{
    discovery::{
        CycleTokenAllowance, DiscoveryConfig, DiscoveryError, DiscoveryFinding, DiscoveryHost,
        DiscoverySnapshot, DiscoverySnapshotProvider, DiscoveryState, DurableDiscoveryCoordinator,
    },
    launcher::BoxFuture,
};
use noko_tasks::{TaskStore, TopicId, WorkItemId};
use std::{path::Path, sync::Arc};

struct UnusedDiscoveryHost;
impl DiscoverySnapshotProvider for UnusedDiscoveryHost {
    fn snapshot<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        Box::pin(async { panic!("unexpected discovery snapshot") })
    }
}
impl DiscoveryHost for UnusedDiscoveryHost {
    fn discover<'a>(
        &'a self,
        _: &'a TopicId,
        _: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>> {
        Box::pin(async { panic!("unexpected discovery") })
    }
    fn stalled_backlog<'a>(&'a self, _: &'a TopicId) -> BoxFuture<'a, Result<(), DiscoveryError>> {
        Box::pin(async { panic!("unexpected discovery") })
    }
}
pub fn coordinator(
    path: &Path,
    tasks: Arc<dyn TaskStore>,
    parent: WorkItemId,
) -> DurableDiscoveryCoordinator {
    let host = Arc::new(UnusedDiscoveryHost);
    DurableDiscoveryCoordinator {
        state: Arc::new(DiscoveryState::open(path, 100).unwrap()),
        tasks,
        host: host.clone(),
        snapshots: host,
        config: DiscoveryConfig {
            parent,
            repo_id: "repo".into(),
            category: "code".into(),
            drone_id: "drone".into(),
            max_attempts: 2,
            max_merge_failures: 2,
            max_cycles: 2,
            cycle_token_limit: 10,
        },
        redactor: noko_redact::Redactor::new(),
    }
}
