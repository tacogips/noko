//! Event-driven autonomous task dispatch and lease management.
use std::sync::Arc;

use noko_clock::Clock;
use noko_tasks::{
    ClaimTaskRequest, ClaimedWorkItem, OutboxDrainToken, TaskError, TaskStore, TopicId, WorkItemId,
};
use tokio::sync::Mutex;

use crate::{host::HostDispatchLease, ids::DroneId, launcher::BoxFuture};

/// The categories and lifetime limits assigned to a worker drone.
#[derive(Debug, Clone)]
pub struct DroneScopePolicy {
    pub drone_id: DroneId,
    pub topic: TopicId,
    pub primary_categories: Vec<String>,
    pub fallback_categories: Vec<String>,
    pub tasks_submitted: u32,
    pub retire_after_tasks: u32,
    pub max_tasks: u32,
    pub token_budget_exhausted: bool,
}

/// Host-provided state for an idle worker and the current topic capacity.
#[derive(Debug, Clone)]
pub struct IdleDrone {
    pub policy: DroneScopePolicy,
    pub tasks_completed: u32,
    pub current_slots: u32,
    pub integration_red: bool,
}

/// A successfully dispatched claim.
#[derive(Debug, Clone)]
pub struct DispatchedClaim {
    pub drone_id: DroneId,
    pub claim: ClaimedWorkItem,
}

/// Results for every worker processed by a queue event.
///
/// `dispatched` records host acceptance even when persisting the dispatch
/// fails. In that case the same drone also appears in `errors`, and its
/// durable pending intent is reconciled before the next dispatch.
#[derive(Debug, Default)]
pub struct QueueEventOutcome {
    pub dispatched: Vec<DispatchedClaim>,
    pub errors: Vec<DroneDispatchError>,
}

/// A worker failure and any failure to release its unaccepted claim.
#[derive(Debug)]
pub struct DroneDispatchError {
    pub drone_id: DroneId,
    pub error: SchedulerError,
    pub release_error: Option<TaskError>,
}

/// Adapter implemented by the drone host. A `Rejected` error proves the claim
/// was not accepted; other errors leave the pending claim intact for recovery.
/// Dispatch returns after acceptance without waiting for heartbeat or completion.
pub trait TaskDroneHost: Send + Sync {
    /// Private directory under which review bundles are quarantined for verification.
    fn bundle_quarantine_root(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Err(SchedulerError::Host(
            "bundle quarantine root is unavailable".into(),
        ))
    }
    /// Repository containing the authoritative integration base objects.
    fn integration_base(&self) -> Result<std::path::PathBuf, SchedulerError> {
        Err(SchedulerError::Host(
            "integration base is unavailable".into(),
        ))
    }
    /// Validate and import the submitted bundle before the task enters review.
    fn validate_review_bundle<'a>(
        &'a self,
        _bundle: &'a std::path::Path,
        _head_sha: &'a str,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async {
            Err(SchedulerError::Host(
                "bundle validation is unavailable".into(),
            ))
        })
    }
    fn idle_drones<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>>;
    /// Authoritative durable acceptance lookup. Errors preserve pending claims.
    fn accepted<'a>(
        &'a self,
        _drone: DroneId,
        _item: &'a WorkItemId,
        _epoch: u64,
    ) -> BoxFuture<'a, Result<bool, SchedulerError>> {
        Box::pin(async {
            Err(SchedulerError::Host(
                "acceptance lookup is unavailable".into(),
            ))
        })
    }
    /// The host must enforce `token_limit` for the entire execution, or reject it.
    fn dispatch<'a>(
        &'a self,
        drone: DroneId,
        claim: &'a ClaimedWorkItem,
        token_limit: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>>;
}

#[derive(Debug, thiserror::Error)]
pub enum SchedulerError {
    #[error(transparent)]
    Task(#[from] TaskError),
    #[error("invalid scheduler configuration: {0}")]
    InvalidConfig(&'static str),
    #[error("drone rejected dispatch: {0}")]
    Rejected(String),
    #[error("drone host: {0}")]
    Host(String),
}

/// Pull queue operations used by the host when work, heartbeats, or completions arrive.
pub trait AutonomousTaskScheduler: Send + Sync {
    fn on_queue_event<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<QueueEventOutcome, SchedulerError>>;
    fn renew_lease_on_heartbeat<'a>(
        &'a self,
        task: &'a WorkItemId,
        drone: &'a DroneId,
        epoch: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>>;
    fn reap_expired<'a>(
        &'a self,
        topic: &'a TopicId,
        drain: OutboxDrainToken,
    ) -> BoxFuture<'a, Result<u32, SchedulerError>>;
    fn submit_for_review<'a>(
        &'a self,
        task: &'a WorkItemId,
        drone: &'a DroneId,
        epoch: u64,
        head_sha: &'a str,
        bundle: &'a std::path::Path,
    ) -> BoxFuture<'a, Result<(), SchedulerError>>;
}

/// Scheduler with serialized queue-event handling and injectable host and clock.
pub struct PullTaskScheduler {
    store: Arc<dyn TaskStore>,
    host: Arc<dyn TaskDroneHost>,
    clock: Arc<dyn Clock>,
    lease_ttl_ms: i64,
    _host_lease: HostDispatchLease,
    queue_lock: Mutex<()>,
    dispatch_lock: Mutex<()>,
    autonomy_budget: crate::discovery::AutonomyBudget,
    dispatch_token_limit: u64,
}

impl PullTaskScheduler {
    pub fn new(
        store: Arc<dyn TaskStore>,
        host: Arc<dyn TaskDroneHost>,
        clock: Arc<dyn Clock>,
        lease_ttl_ms: i64,
        host_lease: HostDispatchLease,
        autonomy_budget: crate::discovery::AutonomyBudget,
        dispatch_token_limit: u64,
    ) -> Result<Self, SchedulerError> {
        if dispatch_token_limit == 0 {
            return Err(SchedulerError::InvalidConfig(
                "dispatch token limit must be positive",
            ));
        }
        if lease_ttl_ms <= 0 {
            return Err(SchedulerError::InvalidConfig("lease TTL must be positive"));
        }
        Ok(Self {
            store,
            host,
            clock,
            lease_ttl_ms,
            _host_lease: host_lease,
            queue_lock: Mutex::new(()),
            dispatch_lock: Mutex::new(()),
            autonomy_budget,
            dispatch_token_limit,
        })
    }
    /// Reconcile durable dispatch acceptances before the host begins dispatching work.
    pub async fn reconcile_dispatch_on_startup(
        &self,
        topic: &TopicId,
    ) -> Result<(), SchedulerError> {
        self.reconcile_dispatch_intents(topic).await
    }

    /// Reconcile interrupted dispatches while holding the machine host lease.
    /// A failed lookup leaves the claim pending and prevents subsequent dispatch.
    pub async fn reconcile_dispatch_intents(&self, topic: &TopicId) -> Result<(), SchedulerError> {
        if !self._host_lease.permits(topic) {
            return Err(SchedulerError::InvalidConfig(
                "dispatch authority belongs to another topic",
            ));
        }
        let _dispatch_guard = self.dispatch_lock.lock().await;
        self.reconcile_locked(topic).await
    }

    async fn reconcile_locked(&self, topic: &TopicId) -> Result<(), SchedulerError> {
        for intent in self.store.pending_dispatch_intents(topic)? {
            let drone = intent
                .drone_id
                .parse()
                .map_err(|_| SchedulerError::InvalidConfig("invalid stored drone id"))?;
            if self
                .host
                .accepted(drone, &intent.item, intent.epoch)
                .await?
            {
                self.store
                    .mark_dispatched(&intent.item, &intent.drone_id, intent.epoch)?;
            } else {
                self.store
                    .release_claim(&intent.item, &intent.drone_id, intent.epoch)?;
            }
        }
        Ok(())
    }
    fn lease_deadline(&self) -> Result<i64, SchedulerError> {
        self.clock
            .now()
            .timestamp_millis()
            .checked_add(self.lease_ttl_ms)
            .ok_or(SchedulerError::InvalidConfig("lease deadline overflow"))
    }
}

impl AutonomousTaskScheduler for PullTaskScheduler {
    fn on_queue_event<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<QueueEventOutcome, SchedulerError>> {
        Box::pin(async move {
            if !self._host_lease.permits(topic) {
                return Err(SchedulerError::InvalidConfig(
                    "dispatch authority belongs to another topic",
                ));
            }
            let _dispatch_guard = self.dispatch_lock.lock().await;
            self.reconcile_locked(topic).await?;
            let budget = self.autonomy_budget.clone();
            if tokio::task::spawn_blocking(move || budget.stopped())
                .await
                .map_err(|e| SchedulerError::Host(e.to_string()))?
                .map_err(|e| SchedulerError::Host(e.to_string()))?
            {
                return Ok(QueueEventOutcome::default());
            }
            let mut outcome = QueueEventOutcome::default();
            for idle in self.host.idle_drones(topic).await? {
                let p = idle.policy;
                if &p.topic != topic {
                    outcome.errors.push(DroneDispatchError {
                        drone_id: p.drone_id,
                        error: SchedulerError::InvalidConfig("idle drone belongs to another topic"),
                        release_error: None,
                    });
                    continue;
                }
                let deadline = match self.lease_deadline() {
                    Ok(deadline) => deadline,
                    Err(error) => {
                        outcome.errors.push(DroneDispatchError {
                            drone_id: p.drone_id,
                            error,
                            release_error: None,
                        });
                        continue;
                    }
                };
                let _guard = self.queue_lock.lock().await;
                let claim = self.store.claim_next_task(ClaimTaskRequest {
                    topic: topic.clone(),
                    drone_id: p.drone_id.to_string(),
                    primary_categories: p.primary_categories,
                    fallback_categories: p.fallback_categories,
                    current_slots: idle.current_slots,
                    integration_red: idle.integration_red,
                    tasks_submitted: p.tasks_submitted,
                    retire_after_tasks: p.retire_after_tasks,
                    tasks_completed: idle.tasks_completed,
                    max_tasks: p.max_tasks,
                    token_budget_exhausted: p.token_budget_exhausted,
                    leased_until_ms: deadline,
                });
                let claim = match claim {
                    Ok(claim) => claim,
                    Err(error) => {
                        outcome.errors.push(DroneDispatchError {
                            drone_id: p.drone_id,
                            error: error.into(),
                            release_error: None,
                        });
                        continue;
                    }
                };
                let Some(claim) = claim else { continue };
                drop(_guard);
                let budget = self.autonomy_budget.clone();
                let limit = self.dispatch_token_limit;
                let reservation = tokio::task::spawn_blocking(move || budget.reserve_tokens(limit))
                    .await
                    .map_err(|e| SchedulerError::Host(e.to_string()))
                    .and_then(|result| result.map_err(|e| SchedulerError::Host(e.to_string())));
                let reserved = match reservation {
                    Ok(reserved) => reserved,
                    Err(error) => {
                        let release_error = self
                            .store
                            .release_claim(
                                &claim.item.id,
                                &p.drone_id.to_string(),
                                claim.lease.attempt_epoch,
                            )
                            .err();
                        outcome.errors.push(DroneDispatchError {
                            drone_id: p.drone_id,
                            error,
                            release_error,
                        });
                        break;
                    }
                };
                if !reserved {
                    self.store.release_claim(
                        &claim.item.id,
                        &p.drone_id.to_string(),
                        claim.lease.attempt_epoch,
                    )?;
                    break;
                }
                if let Err(error) = self
                    .host
                    .dispatch(p.drone_id, &claim, self.dispatch_token_limit)
                    .await
                {
                    let release_error = if matches!(error, SchedulerError::Rejected(_)) {
                        self.store
                            .release_claim(
                                &claim.item.id,
                                &p.drone_id.to_string(),
                                claim.lease.attempt_epoch,
                            )
                            .err()
                    } else {
                        None
                    };
                    outcome.errors.push(DroneDispatchError {
                        drone_id: p.drone_id,
                        error,
                        release_error,
                    });
                    continue;
                }
                let marked = self.store.mark_dispatched(
                    &claim.item.id,
                    &p.drone_id.to_string(),
                    claim.lease.attempt_epoch,
                );
                if let Err(error) = marked {
                    outcome.errors.push(DroneDispatchError {
                        drone_id: p.drone_id,
                        error: error.into(),
                        release_error: None,
                    });
                }
                outcome.dispatched.push(DispatchedClaim {
                    drone_id: p.drone_id,
                    claim,
                });
            }
            Ok(outcome)
        })
    }
    fn renew_lease_on_heartbeat<'a>(
        &'a self,
        task: &'a WorkItemId,
        drone: &'a DroneId,
        epoch: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            let _guard = self.queue_lock.lock().await;
            self.store
                .renew_lease(task, &drone.to_string(), epoch, self.lease_deadline()?)?;
            Ok(())
        })
    }
    fn reap_expired<'a>(
        &'a self,
        topic: &'a TopicId,
        drain: OutboxDrainToken,
    ) -> BoxFuture<'a, Result<u32, SchedulerError>> {
        Box::pin(async move {
            if !self._host_lease.permits(topic) {
                return Err(SchedulerError::InvalidConfig(
                    "dispatch authority belongs to another topic",
                ));
            }
            let _dispatch_guard = self.dispatch_lock.lock().await;
            let _guard = self.queue_lock.lock().await;
            let now = self.clock.now().timestamp_millis();
            let cutoff = drain.cutoff_ms().map_or(now, |cutoff| now.min(cutoff));
            let expired = self.store.expire_leases(topic, cutoff, drain)?;
            u32::try_from(expired.len())
                .map_err(|_| SchedulerError::InvalidConfig("too many expired leases"))
        })
    }
    fn submit_for_review<'a>(
        &'a self,
        task: &'a WorkItemId,
        drone: &'a DroneId,
        epoch: u64,
        head_sha: &'a str,
        bundle: &'a std::path::Path,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async move {
            let base = self.host.integration_base()?;
            let quarantine = self.host.bundle_quarantine_root()?;
            let bundle_path = bundle.to_owned();
            let head = head_sha.to_owned();
            let item = *task;
            let proof = tokio::task::spawn_blocking(move || {
                noko_tasks::validate_git_bundle_delta(
                    &bundle_path,
                    &head,
                    &base,
                    &quarantine,
                    &item,
                    epoch,
                )
            })
            .await
            .map_err(|e| SchedulerError::Host(format!("bundle validation task failed: {e}")))??;
            self.host.validate_review_bundle(bundle, head_sha).await?;
            let _guard = self.queue_lock.lock().await;
            self.store
                .submit_for_review(task, &drone.to_string(), epoch, proof)?;
            Ok(())
        })
    }
}
