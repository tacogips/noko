//! Composition of the autonomous services and their shared safety controls.
//!
//! The caller owns the lifecycle and must provide hosts that enforce token
//! limits. This constructor does not enable autonomous work on its own.
use std::{path::PathBuf, sync::Arc};

use noko_clock::Clock;
use noko_orchestrator::{
    discovery::{
        AuthoritativeDiscoverySnapshotProvider, AutonomyBudget, DiscoveryConfig, DiscoveryHost,
        DiscoveryPolicyProvider, DiscoveryState, DurableDiscoveryCoordinator,
    },
    host::HostDispatchCoordinator,
    merge_queue::{
        DurableMergeIntegrator,
        git::{GitMergeWorkspace, sandbox::NokoSandboxRunner},
    },
    task_host_acceptance::TaskHostAcceptanceAdapter,
    task_pool::{PullTaskScheduler, TaskDroneHost},
};
use noko_tasks::{SqliteTaskStore, TopicId, TopicOutbox, WorkItemId};

/// A durable, attempt-fenced worker completion.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct AutonomyCompletion {
    pub task: WorkItemId,
    pub drone: String,
    pub epoch: u64,
    pub head_sha: String,
    pub bundle: PathBuf,
}

impl AutonomyCompletion {
    /// Persist a completion under the same task and epoch carried in its payload.
    pub fn enqueue(self, outbox: &TopicOutbox<Self>) -> Result<(), noko_tasks::TaskError> {
        let task = self.task;
        let epoch = self.epoch;
        outbox.enqueue_fenced(&task, epoch, self)
    }
}

#[cfg(test)]
#[path = "autonomy_completion_tests.rs"]
mod completion_tests;

#[path = "autonomy_lifecycle.rs"]
mod lifecycle;
pub use lifecycle::AutonomyHandle;

/// Dependencies required to compose an autonomous topic runtime.
pub struct AutonomyRuntimeInputs {
    pub tasks: Arc<SqliteTaskStore>,
    pub task_host: Arc<dyn TaskDroneHost>,
    pub discovery_host: Arc<dyn DiscoveryHost>,
    pub discovery_policy: Arc<dyn DiscoveryPolicyProvider>,
    pub host_coordinator: HostDispatchCoordinator,
    pub topic: TopicId,
    pub clock: Arc<dyn Clock>,
    pub repository: PathBuf,
    pub scratch: PathBuf,
    pub sandbox: AutonomySandboxInputs,
    pub budget_path: PathBuf,
    pub session_token_budget: u64,
    pub dispatch_token_limit: u64,
    pub merge_token_limit: u64,
    pub lease_ttl_ms: i64,
    pub discovery_config: DiscoveryConfig,
    pub redactor: noko_redact::Redactor,
}

/// Sandbox inputs used to derive the protected Git common directory from the repository.
pub struct AutonomySandboxInputs {
    pub git: PathBuf,
    pub test: PathBuf,
    pub test_args: Vec<String>,
    pub policy: noko_sandbox::SandboxPolicy,
    pub host: noko_sandbox::HostPaths,
    pub timeout: std::time::Duration,
}

/// Composed services awaiting startup recovery.
///
/// Dispatch is only accessible through the handle returned by `startup`.
///
/// ```compile_fail
/// # fn before_startup(runtime: &noko::composition::autonomy::AutonomyRuntime) {
/// let _ = runtime.scheduler();
/// # }
/// ```
pub struct AutonomyRuntime {
    tasks: Arc<SqliteTaskStore>,
    scheduler: Arc<PullTaskScheduler>,
    merge: Arc<DurableMergeIntegrator>,
    discovery: Arc<DurableDiscoveryCoordinator>,
    budget: AutonomyBudget,
    topic: TopicId,
    clock: Arc<dyn Clock>,
    outbox: Option<Arc<TopicOutbox<AutonomyCompletion>>>,
}

/// Services whose startup reconciliation and merge recovery succeeded.
pub struct StartedAutonomyRuntime(AutonomyRuntime);

impl StartedAutonomyRuntime {
    pub fn scheduler(&self) -> &PullTaskScheduler {
        &self.0.scheduler
    }
    pub fn merge(&self) -> &DurableMergeIntegrator {
        &self.0.merge
    }
    pub fn discovery(&self) -> &DurableDiscoveryCoordinator {
        &self.0.discovery
    }
    /// Drain this topic's durable completions before reaping leases.
    pub async fn drain_and_reap(
        &self,
        outbox: Arc<TopicOutbox<AutonomyCompletion>>,
        cutoff: i64,
    ) -> Result<(), String> {
        lifecycle::drain_and_reap(
            outbox,
            self.0.scheduler.clone(),
            self.0.topic.clone(),
            cutoff,
        )
        .await
    }
    pub fn budget(&self) -> &AutonomyBudget {
        &self.0.budget
    }
}
impl AutonomyRuntime {
    /// Compose services without starting dispatch. Startup recovery must succeed first.
    pub fn new(inputs: AutonomyRuntimeInputs) -> Result<Self, String> {
        let state = Arc::new(
            DiscoveryState::open(&inputs.budget_path, inputs.session_token_budget)
                .map_err(|e| e.to_string())?,
        );
        Self::with_shared_state(inputs, state)
    }

    /// Compose a topic using the serve session's shared budget and kill switch.
    pub fn with_shared_state(
        inputs: AutonomyRuntimeInputs,
        state: Arc<DiscoveryState>,
    ) -> Result<Self, String> {
        let budget = AutonomyBudget::new(state.clone());
        let sandbox = NokoSandboxRunner::for_repository(
            inputs.sandbox.git,
            inputs.sandbox.test,
            inputs.sandbox.test_args,
            inputs.sandbox.policy,
            inputs.sandbox.host,
            inputs.sandbox.timeout,
            &inputs.repository,
        )
        .map_err(|e| e.to_string())?;
        let workspace = Arc::new(
            GitMergeWorkspace::new(inputs.repository, inputs.scratch, Arc::new(sandbox))
                .map_err(|e| e.to_string())?,
        );
        let snapshots = Arc::new(AuthoritativeDiscoverySnapshotProvider::new(
            inputs.tasks.clone(),
            workspace.clone(),
            inputs.discovery_policy,
        ));
        let host = Arc::new(TaskHostAcceptanceAdapter::new(
            inputs.task_host,
            inputs.host_coordinator.acceptance_reader(),
        ));
        let lease = inputs
            .host_coordinator
            .take_topic_lease(&inputs.topic)
            .ok_or("topic dispatch lease already issued")?;
        let scheduler = Arc::new(
            PullTaskScheduler::new(
                inputs.tasks.clone(),
                host,
                inputs.clock.clone(),
                inputs.lease_ttl_ms,
                lease,
                budget.clone(),
                inputs.dispatch_token_limit,
            )
            .map_err(|e| e.to_string())?,
        );
        let merge = Arc::new(DurableMergeIntegrator::new(
            inputs.tasks.clone(),
            workspace,
            budget.clone(),
            inputs.merge_token_limit,
        ));
        let discovery = Arc::new(DurableDiscoveryCoordinator {
            state,
            tasks: inputs.tasks.clone(),
            host: inputs.discovery_host,
            snapshots,
            config: inputs.discovery_config,
            redactor: inputs.redactor,
        });
        Ok(Self {
            tasks: inputs.tasks,
            scheduler,
            merge,
            discovery,
            budget,
            topic: inputs.topic,
            clock: inputs.clock,
            outbox: None,
        })
    }

    /// Attach the serve-owned fenced outbox before startup.
    pub fn with_outbox(mut self, outbox: Arc<TopicOutbox<AutonomyCompletion>>) -> Self {
        self.outbox = Some(outbox);
        self
    }

    /// Reconcile host acceptances and complete merge recovery before dispatch.
    pub async fn startup(self, topic: &TopicId) -> Result<StartedAutonomyRuntime, String> {
        if &self.topic != topic {
            return Err("runtime belongs to another topic".into());
        }
        self.scheduler
            .reconcile_dispatch_on_startup(topic)
            .await
            .map_err(|e| e.to_string())?;
        let merge = self.merge.clone();
        let topic = topic.clone();
        let recovered = tokio::task::spawn_blocking(move || merge.startup_recovery(&topic))
            .await
            .map_err(|e| e.to_string())?
            .map_err(|e| e.to_string())?;
        if !recovered {
            return Err("merge startup recovery left the topic red".into());
        }
        Ok(StartedAutonomyRuntime(self))
    }
}
