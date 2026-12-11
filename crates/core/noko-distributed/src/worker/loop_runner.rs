//! Lease-aware worker lifecycle.
use std::{sync::Arc, time::Duration};

use noko_clock::Clock;
use noko_fsafe::Root;
use tokio::{
    sync::{OwnedSemaphorePermit, Semaphore},
    task::{JoinError, JoinSet},
};
use tokio_util::sync::CancellationToken;

use super::{WorkerEvent, WorkerExecutor};
use crate::{
    controller::{ControllerError, FileJobController},
    model::{Job, JobEvent, JobOutcome, JobResult, LeaseCredentials},
};

/// Claim tasks hand their permit back with the result, so a slot is reused only
/// after the loop has inspected the outcome of the claim that held it.
type Claims = JoinSet<(OwnedSemaphorePermit, Result<(), ControllerError>)>;
type Joined = Result<(OwnedSemaphorePermit, Result<(), ControllerError>), JoinError>;

/// Executes claimed jobs while holding and renewing a controller lease.
pub struct WorkerLoop {
    pub controller: Arc<FileJobController>,
    pub executor: Arc<WorkerExecutor>,
    pub workspace_root: Arc<Root>,
    pub clock: Arc<dyn Clock>,
    pub worker_id: String,
    pub capacity: u32,
    pub lease_duration: Duration,
}

impl WorkerLoop {
    /// Register once and process claims until cancellation.
    ///
    /// Losing the lease on one job does not end the loop.
    pub async fn run(&self, cancel: CancellationToken) -> Result<(), ControllerError> {
        self.run_with_groups(cancel, Vec::new()).await
    }

    /// Register with the supplied operator-controlled placement groups.
    ///
    /// Up to `capacity` claims execute concurrently, each on its own task.
    ///
    /// Cancelling `cancel` stops claiming, cancels every in-flight job and
    /// returns once all of them have stopped. A fatal error, whether from a
    /// claim task (including a panic) or from claiming itself, also stops
    /// claiming, but sibling jobs are deliberately not cancelled: that would
    /// record unrelated jobs as cancelled in the controller. They run to
    /// completion (still honoring `cancel`) before the first fatal error is
    /// returned. Dropping the returned future aborts in-flight claim tasks.
    pub async fn run_with_groups(
        &self,
        cancel: CancellationToken,
        groups: Vec<String>,
    ) -> Result<(), ControllerError> {
        let lease = chrono::Duration::from_std(self.lease_duration)
            .map_err(|_| ControllerError::InvalidJob)?;
        if self.lease_duration.is_zero() {
            return Err(ControllerError::InvalidJob);
        }
        let incarnation = self
            .controller
            .register_with_groups(&self.worker_id, self.capacity, groups)
            .await?;
        let mut claims = Claims::new();
        let mut fatal = self
            .claim_until_stopped(&incarnation, &cancel, lease, &mut claims)
            .await
            .err();
        while let Some(joined) = claims.join_next().await {
            if let Err(error) = claim_outcome(joined) {
                fatal.get_or_insert(error);
            }
        }
        fatal.map_or(Ok(()), Err)
    }

    /// Spawn claims into `claims` until cancellation or the first fatal error.
    /// The caller owns draining whatever is still running on return.
    async fn claim_until_stopped(
        &self,
        incarnation: &str,
        cancel: &CancellationToken,
        lease: chrono::Duration,
        claims: &mut Claims,
    ) -> Result<(), ControllerError> {
        // Registration has already bounded `capacity`.
        let slots = Arc::new(Semaphore::new(self.capacity as usize));
        let runner = ClaimRunner {
            controller: self.controller.clone(),
            executor: self.executor.clone(),
            workspace_root: self.workspace_root.clone(),
            clock: self.clock.clone(),
            lease_duration: self.lease_duration,
        };
        loop {
            let permit = loop {
                tokio::select! {
                    biased;
                    () = cancel.cancelled() => return Ok(()),
                    Some(joined) = claims.join_next() => claim_outcome(joined)?,
                    permit = slots.clone().acquire_owned() => {
                        break permit.map_err(|error| ControllerError::Store(error.to_string()))?;
                    }
                }
            };
            // Never raced against other events: dropping a claim midway could
            // abandon a lease that was already persisted.
            match self
                .controller
                .claim(&self.worker_id, incarnation, lease)
                .await?
            {
                Some(job) => {
                    let runner = runner.clone();
                    let parent = cancel.clone();
                    claims.spawn(async move {
                        let result = runner.run_claim(job, &parent, lease).await;
                        (permit, result)
                    });
                }
                None => {
                    drop(permit);
                    tokio::select! {
                        biased;
                        () = cancel.cancelled() => return Ok(()),
                        Some(joined) = claims.join_next() => claim_outcome(joined)?,
                        () = self.clock.sleep(Duration::from_millis(100)) => {},
                    }
                }
            }
        }
    }
}

/// A stale lease is scoped to one job: it was cancelled, expired or fenced, and
/// `run_claim` has already stopped execution, so the loop keeps serving. Every
/// other failure, including a superseded worker or a panic, is fatal.
fn claim_outcome(joined: Joined) -> Result<(), ControllerError> {
    match joined {
        Ok((_, Ok(()) | Err(ControllerError::StaleLease))) => Ok(()),
        Ok((_, Err(error))) => Err(error),
        Err(error) => Err(ControllerError::Store(format!(
            "claim task failed: {error}"
        ))),
    }
}

/// The state one claim task needs, detached from the borrowing `WorkerLoop`.
#[derive(Clone)]
struct ClaimRunner {
    controller: Arc<FileJobController>,
    executor: Arc<WorkerExecutor>,
    workspace_root: Arc<Root>,
    clock: Arc<dyn Clock>,
    lease_duration: Duration,
}

impl ClaimRunner {
    async fn run_claim(
        &self,
        job: Job,
        parent: &CancellationToken,
        lease_duration: chrono::Duration,
    ) -> Result<(), ControllerError> {
        let lease = job.lease.as_ref().ok_or(ControllerError::StaleLease)?;
        let credentials = LeaseCredentials {
            worker_id: lease.worker_id.clone(),
            incarnation: lease.incarnation.clone(),
            token: lease.token.clone(),
        };
        let event = JobEvent {
            seq: job.event_count,
            kind: "worker.started".into(),
            payload: serde_json::Value::Null,
            timestamp: self.clock.now(),
        };
        if let Err(error) = self
            .controller
            .append_events(&job.id, &credentials, &[event])
            .await
        {
            let _ = self
                .controller
                .acknowledge_stopped(&job.id, &credentials)
                .await;
            return Err(error);
        }
        let cancel = parent.child_token();
        let (events_tx, mut events_rx) = tokio::sync::mpsc::channel(64);
        let mut next_seq = job.event_count + 1;
        let execution = self.executor.execute_job_with_events(
            &self.workspace_root,
            &job.request,
            cancel.clone(),
            Some(events_tx),
        );
        tokio::pin!(execution);
        let renew_interval =
            chrono::Duration::from_std((self.lease_duration / 3).max(Duration::from_nanos(1)))
                .map_err(|_| ControllerError::InvalidJob)?;
        let mut renewal = self.clock.sleep_until(
            self.clock
                .now()
                .checked_add_signed(renew_interval)
                .unwrap_or(chrono::DateTime::<chrono::Utc>::MAX_UTC),
        );
        let result = loop {
            tokio::select! {
                biased;
                () = parent.cancelled() => {
                    cancel.cancel();
                    drop(events_rx);
                    let cancellation = self.controller.cancel(&job.id).await;
                    let _ = execution.await;
                    cancellation?;
                    self.controller.acknowledge_stopped(&job.id, &credentials).await?;
                    return Ok(());
                },
                () = &mut renewal => {
                    if let Err(error) = self.controller.renew(&job.id, &credentials, lease_duration).await {
                        cancel.cancel();
                        drop(events_rx);
                        let _ = execution.await;
                        let _ = self.controller.acknowledge_stopped(&job.id, &credentials).await;
                        return Err(error);
                    }
                    renewal = self.clock.sleep_until(self.clock.now().checked_add_signed(renew_interval).unwrap_or(chrono::DateTime::<chrono::Utc>::MAX_UTC));
                },
                result = &mut execution => {
                    if parent.is_cancelled() {
                        self.controller.cancel(&job.id).await?;
                        self.controller.acknowledge_stopped(&job.id, &credentials).await?;
                        return Ok(());
                    }
                    while let Ok(event) = events_rx.try_recv() {
                        if let Err(error) = self.relay_events(&job.id, &credentials, &mut next_seq, event, &mut events_rx).await {
                            let _ = self.controller.acknowledge_stopped(&job.id, &credentials).await;
                            return Err(error);
                        }
                    }
                    break result;
                },
                Some(event) = events_rx.recv() => {
                    if let Err(error) = self.relay_events(&job.id, &credentials, &mut next_seq, event, &mut events_rx).await {
                        cancel.cancel();
                        drop(events_rx);
                        let _ = execution.await;
                        let _ = self.controller.acknowledge_stopped(&job.id, &credentials).await;
                        return Err(error);
                    }
                }
            }
        };
        let result = result.unwrap_or_else(|failure| JobResult {
            outcome: JobOutcome::Failed,
            output: serde_json::Value::Null,
            artifacts: Vec::new(),
            error: Some(format!("{failure:?}")),
        });
        match self
            .controller
            .complete(&job.id, &credentials, result)
            .await
        {
            Ok(()) => Ok(()),
            Err(error) => {
                let _ = self
                    .controller
                    .acknowledge_stopped(&job.id, &credentials)
                    .await;
                Err(error)
            }
        }
    }

    async fn relay_events(
        &self,
        job_id: &str,
        credentials: &LeaseCredentials,
        next_seq: &mut u64,
        first: WorkerEvent,
        receiver: &mut tokio::sync::mpsc::Receiver<WorkerEvent>,
    ) -> Result<(), ControllerError> {
        let mut batch = Vec::with_capacity(16);
        let mut event = Some(first);
        while let Some(item) = event {
            batch.push(JobEvent {
                seq: *next_seq,
                kind: item.kind,
                payload: item.payload,
                timestamp: self.clock.now(),
            });
            *next_seq += 1;
            event = if batch.len() < 16 {
                receiver.try_recv().ok()
            } else {
                None
            };
        }
        self.controller
            .append_events(job_id, credentials, &batch)
            .await
    }
}
