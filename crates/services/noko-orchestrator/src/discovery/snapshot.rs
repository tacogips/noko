use super::{DiscoveryError, DiscoverySnapshot, DiscoverySnapshotProvider};
use crate::{launcher::BoxFuture, merge_queue::MergeWorkspace};
use noko_tasks::{SqliteTaskStore, TopicId};
use std::sync::Arc;

/// Trusted control-plane inputs governing discovery timing and escalation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DiscoveryPolicy {
    pub sla_breached: bool,
    pub periodic_due: bool,
    pub cooldown_elapsed: bool,
}

/// Supplies current SLA and cadence decisions from the control plane.
pub trait DiscoveryPolicyProvider: Send + Sync {
    fn policy(&self, topic: &TopicId) -> Result<DiscoveryPolicy, DiscoveryError>;
}

/// Reads task state and the integration ref from their respective authorities.
pub struct AuthoritativeDiscoverySnapshotProvider {
    tasks: Arc<SqliteTaskStore>,
    workspace: Arc<dyn MergeWorkspace>,
    policy: Arc<dyn DiscoveryPolicyProvider>,
}

impl AuthoritativeDiscoverySnapshotProvider {
    #[must_use]
    pub fn new(
        tasks: Arc<SqliteTaskStore>,
        workspace: Arc<dyn MergeWorkspace>,
        policy: Arc<dyn DiscoveryPolicyProvider>,
    ) -> Self {
        Self {
            tasks,
            workspace,
            policy,
        }
    }
}

impl DiscoverySnapshotProvider for AuthoritativeDiscoverySnapshotProvider {
    fn snapshot<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>> {
        let tasks = self.tasks.clone();
        let workspace = self.workspace.clone();
        let policy = self.policy.clone();
        let topic = topic.clone();
        Box::pin(async move {
            tokio::task::spawn_blocking(move || {
                let state = tasks.discovery_task_snapshot(&topic)?;
                let tip = workspace
                    .tip(&topic)
                    .map_err(|error| DiscoveryError::Host(error.to_string()))?;
                let policy = policy.policy(&topic)?;
                Ok(DiscoverySnapshot {
                    statuses: state.statuses,
                    claimable: state.claimable,
                    active: state.active,
                    integration_red: state.integration_red,
                    tip,
                    sla_breached: policy.sla_breached,
                    periodic_due: policy.periodic_due,
                    cooldown_elapsed: policy.cooldown_elapsed,
                })
            })
            .await?
        })
    }
}

/// Policy backed by the resolved topic pool and durable task and cycle state.
pub struct ResolvedPoolDiscoveryPolicy {
    topic: TopicId,
    pool: noko_workflow::model::ResolvedAutonomousPool,
    tasks: Arc<SqliteTaskStore>,
    state: Arc<super::DiscoveryState>,
    clock: Arc<dyn noko_clock::Clock>,
}

impl ResolvedPoolDiscoveryPolicy {
    #[must_use]
    pub fn new(
        topic: TopicId,
        pool: noko_workflow::model::ResolvedAutonomousPool,
        tasks: Arc<SqliteTaskStore>,
        state: Arc<super::DiscoveryState>,
        clock: Arc<dyn noko_clock::Clock>,
    ) -> Self {
        Self {
            topic,
            pool,
            tasks,
            state,
            clock,
        }
    }
}

impl DiscoveryPolicyProvider for ResolvedPoolDiscoveryPolicy {
    fn policy(&self, topic: &TopicId) -> Result<DiscoveryPolicy, DiscoveryError> {
        if *topic != self.topic {
            return Err(DiscoveryError::Invalid("discovery policy topic mismatch"));
        }
        let now = self.clock.now().timestamp();
        let review = self
            .tasks
            .discovery_task_snapshot(topic)?
            .oldest_pending_review;
        let sla_seconds = self.pool.pending_review_sla_minutes.saturating_mul(60);
        let sla_breached = review.is_some_and(|time| {
            u64::try_from(now.saturating_sub(time.timestamp())).unwrap_or(0) >= sla_seconds
        });
        let last = self.state.last_cycle_at(topic)?;
        let periodic_due = self.pool.discovery_cadence_minutes.is_some_and(|minutes| {
            last.is_none_or(|at| {
                u64::try_from(now.saturating_sub(at)).unwrap_or(0) >= minutes.saturating_mul(60)
            })
        });
        Ok(DiscoveryPolicy {
            sla_breached,
            periodic_due,
            cooldown_elapsed: true,
        })
    }
}
