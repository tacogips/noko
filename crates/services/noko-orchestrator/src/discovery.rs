//! Typed, approval-gated discovery with durable cycle and session accounting.
mod snapshot;
mod state;
pub use snapshot::{
    AuthoritativeDiscoverySnapshotProvider, DiscoveryPolicy, DiscoveryPolicyProvider,
    ResolvedPoolDiscoveryPolicy,
};
use state::CycleReservation;
pub use state::DiscoveryState;

use crate::launcher::BoxFuture;
use noko_tasks::{DiscoveredItemRequest, KanbanStatus, TaskError, TaskStore, TopicId, WorkItemId};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

/// A constrained class of finding; arbitrary scheduling instructions are not accepted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FailureClass {
    TestFailure,
    MissingTest,
    SpecMismatch,
    Regression,
}
impl FailureClass {
    fn name(self) -> &'static str {
        match self {
            Self::TestFailure => "test_failure",
            Self::MissingTest => "missing_test",
            Self::SpecMismatch => "spec_mismatch",
            Self::Regression => "regression",
        }
    }
}
/// A finding from a discovery drone. The excerpt is bounded and redacted by the coordinator.
#[derive(Debug, Clone)]
pub struct DiscoveryFinding {
    pub test_id: String,
    pub spec_ref: Option<String>,
    pub failure_class: FailureClass,
    pub redacted_excerpt: String,
}
/// Snapshot supplied by the host from its authoritative task and integration state.
#[derive(Debug, Clone)]
pub struct DiscoverySnapshot {
    pub statuses: Vec<KanbanStatus>,
    pub claimable: u32,
    pub active: u32,
    pub sla_breached: bool,
    pub integration_red: bool,
    pub tip: String,
    pub periodic_due: bool,
    pub cooldown_elapsed: bool,
}
/// Control-plane filing configuration; never supplied by the drone.
#[derive(Debug, Clone)]
pub struct DiscoveryConfig {
    pub parent: WorkItemId,
    pub repo_id: String,
    pub category: String,
    pub drone_id: String,
    pub max_attempts: u32,
    pub max_merge_failures: u32,
    pub max_cycles: u32,
    /// A pre-reserved upper bound on tokens for this cycle.
    pub cycle_token_limit: u64,
}
#[derive(Debug, thiserror::Error)]
pub enum DiscoveryError {
    #[error(transparent)]
    Task(#[from] TaskError),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error("discovery host: {0}")]
    Host(String),
    #[error("invalid discovery configuration: {0}")]
    Invalid(&'static str),
    #[error("blocking discovery state task failed: {0}")]
    Join(#[from] tokio::task::JoinError),
    #[error("discovery state lock poisoned")]
    Poisoned,
}
/// Provides a consistent snapshot from authoritative task and integration state.
pub trait DiscoverySnapshotProvider: Send + Sync {
    fn snapshot<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoverySnapshot, DiscoveryError>>;
}
/// Atomic allowance used by the trusted host to authorize token consumption before use.
#[derive(Debug)]
pub struct CycleTokenAllowance {
    limit: u64,
    used: AtomicU64,
}
impl CycleTokenAllowance {
    fn new(limit: u64) -> Self {
        Self {
            limit,
            used: AtomicU64::new(0),
        }
    }
    /// Atomically charge tokens; a failed charge must prevent their use.
    pub fn try_consume(&self, tokens: u64) -> bool {
        self.used
            .try_update(Ordering::AcqRel, Ordering::Acquire, |used| {
                used.checked_add(tokens)
                    .filter(|total| *total <= self.limit)
            })
            .is_ok()
    }
    #[must_use]
    pub fn limit(&self) -> u64 {
        self.limit
    }
}
/// Trusted execution host must charge the allowance before consuming tokens.
pub trait DiscoveryHost: Send + Sync {
    fn discover<'a>(
        &'a self,
        topic: &'a TopicId,
        allowance: Arc<CycleTokenAllowance>,
    ) -> BoxFuture<'a, Result<Vec<DiscoveryFinding>, DiscoveryError>>;
    fn stalled_backlog<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<(), DiscoveryError>>;
}
#[derive(Debug, PartialEq, Eq)]
pub enum DiscoveryOutcome {
    Skipped,
    StalledBacklog,
    Stopped,
    BudgetExhausted,
    Completed { filed: usize },
}
/// Planned coordinator interface.
pub trait DiscoveryCoordinator: Send + Sync {
    fn run_if_drained<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoveryOutcome, DiscoveryError>>;
    fn run_periodic_sweep<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoveryOutcome, DiscoveryError>>;
}
/// Cloneable durable budget and kill switch shared by autonomous roles.
#[derive(Clone)]
pub struct AutonomyBudget(Arc<DiscoveryState>);
impl AutonomyBudget {
    #[must_use]
    pub fn new(state: Arc<DiscoveryState>) -> Self {
        Self(state)
    }
    /// Whether two handles share the same budget and kill-switch authority.
    #[must_use]
    pub fn shares_authority_with(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
    pub fn stop(&self) -> Result<(), DiscoveryError> {
        self.0.stop()
    }
    pub fn stopped(&self) -> Result<bool, DiscoveryError> {
        self.0.stopped()
    }
    pub fn reserve_tokens(&self, amount: u64) -> Result<bool, DiscoveryError> {
        self.0.reserve_tokens(amount)
    }
}
/// Coordinates the host and durable task store; state can be shared with all autonomous roles.
pub struct DurableDiscoveryCoordinator {
    pub state: Arc<DiscoveryState>,
    pub tasks: Arc<dyn TaskStore>,
    pub host: Arc<dyn DiscoveryHost>,
    pub snapshots: Arc<dyn DiscoverySnapshotProvider>,
    pub config: DiscoveryConfig,
    pub redactor: noko_redact::Redactor,
}
impl DurableDiscoveryCoordinator {
    /// A cloneable handle for all autonomous services in this session.
    #[must_use]
    pub fn autonomy_budget(&self) -> AutonomyBudget {
        AutonomyBudget::new(self.state.clone())
    }
    /// Approve a proposed finding through the task store's validation rules.
    pub fn approve_proposed(
        &self,
        item: &WorkItemId,
        zones: Vec<String>,
        approval_digest: &str,
    ) -> Result<(), DiscoveryError> {
        self.tasks
            .approve_proposed_item(item, zones, approval_digest)?;
        Ok(())
    }
    async fn stopped(&self) -> Result<bool, DiscoveryError> {
        let state = self.state.clone();
        tokio::task::spawn_blocking(move || state.stopped()).await?
    }
    async fn run(
        &self,
        topic: &TopicId,
        periodic: bool,
    ) -> Result<DiscoveryOutcome, DiscoveryError> {
        if self.stopped().await? {
            return Ok(DiscoveryOutcome::Stopped);
        }
        let s = self.snapshots.snapshot(topic).await?;
        if self.stopped().await? {
            return Ok(DiscoveryOutcome::Stopped);
        }
        let todo = s.statuses.contains(&KanbanStatus::Todo);
        if s.sla_breached || (todo && s.claimable == 0 && s.active == 0) {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| DiscoveryError::Invalid("clock before epoch"))?
                .as_secs();
            let now = i64::try_from(now).map_err(|_| DiscoveryError::Invalid("clock overflow"))?;
            let state = self.state.clone();
            let owned_topic = topic.clone();
            let reserved =
                tokio::task::spawn_blocking(move || state.reserve_escalation(&owned_topic, now))
                    .await??;
            if reserved && let Err(error) = self.host.stalled_backlog(topic).await {
                let state = self.state.clone();
                let owned_topic = topic.clone();
                tokio::task::spawn_blocking(move || state.release_escalation(&owned_topic, now))
                    .await??;
                return Err(error);
            }
            return Ok(DiscoveryOutcome::StalledBacklog);
        }
        let pending = s.statuses.iter().any(|s| {
            matches!(
                s,
                KanbanStatus::Proposed
                    | KanbanStatus::Todo
                    | KanbanStatus::InProgress
                    | KanbanStatus::PendingReview
                    | KanbanStatus::ApprovedForMerge
                    | KanbanStatus::VerifyingIntegration
            )
        });
        if s.integration_red
            || s.tip.is_empty()
            || !s.cooldown_elapsed
            || s.statuses.contains(&KanbanStatus::Proposed)
            || (if periodic { !s.periodic_due } else { pending })
        {
            return Ok(DiscoveryOutcome::Skipped);
        }
        // Reservation is durable before invoking the host: host errors consume the cycle.
        let state = self.state.clone();
        let topic_owned = topic.clone();
        let tip = s.tip.clone();
        let max = self.config.max_cycles;
        let limit = self.config.cycle_token_limit;
        let cycle = match tokio::task::spawn_blocking(move || {
            state.reserve_cycle(&topic_owned, &tip, max, limit)
        })
        .await??
        {
            CycleReservation::Reserved(cycle) => cycle,
            CycleReservation::Skipped => return Ok(DiscoveryOutcome::Skipped),
            CycleReservation::Stopped => return Ok(DiscoveryOutcome::Stopped),
            CycleReservation::BudgetExhausted => return Ok(DiscoveryOutcome::BudgetExhausted),
        };
        let findings = {
            let future = self.host.discover(
                topic,
                Arc::new(CycleTokenAllowance::new(self.config.cycle_token_limit)),
            );
            tokio::pin!(future);
            loop {
                tokio::select! {
                    result = &mut future => break result?,
                    () = tokio::time::sleep(std::time::Duration::from_millis(50)) => if self.stopped().await? { return Ok(DiscoveryOutcome::Stopped); },
                }
            }
        };
        // Validate the complete batch before performing any persistent writes.
        if findings.iter().any(|finding| {
            finding.test_id.trim().is_empty()
                || finding.test_id.len() > 512
                || finding.spec_ref.as_ref().is_some_and(|v| v.len() > 512)
        }) {
            return Err(DiscoveryError::Invalid("invalid finding identity"));
        }
        let mut filed = 0;
        for finding in findings {
            if self.stopped().await? {
                return Ok(DiscoveryOutcome::Stopped);
            }
            let test_id = self.redactor.redact_str(&finding.test_id).to_string();
            let spec_ref = finding
                .spec_ref
                .as_ref()
                .map(|v| self.redactor.redact_str(v).to_string());
            let excerpt = self
                .redactor
                .redact_str(&finding.redacted_excerpt)
                .chars()
                .take(1024)
                .collect();
            let request = DiscoveredItemRequest {
                topic: topic.clone(),
                parent: self.config.parent,
                repo_id: self.config.repo_id.clone(),
                category: self.config.category.clone(),
                title: format!("Discovery: {test_id}"),
                test_id,
                spec_ref,
                excerpt,
                failure_class: finding.failure_class.name().into(),
                cycle,
                drone_id: self.config.drone_id.clone(),
                max_attempts: self.config.max_attempts,
                max_merge_failures: self.config.max_merge_failures,
            };
            filed += usize::from(self.tasks.file_discovered_item(request)?.is_some());
        }
        Ok(DiscoveryOutcome::Completed { filed })
    }
}
impl DiscoveryCoordinator for DurableDiscoveryCoordinator {
    fn run_if_drained<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoveryOutcome, DiscoveryError>> {
        Box::pin(self.run(topic, false))
    }
    fn run_periodic_sweep<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<DiscoveryOutcome, DiscoveryError>> {
        Box::pin(self.run(topic, true))
    }
}
