//! Lease-aware worker lifecycle.
use std::{sync::Arc, time::Duration};

use noko_clock::Clock;
use noko_fsafe::Root;
use tokio_util::sync::CancellationToken;

use super::{WorkerEvent, WorkerExecutor};
use crate::{
    controller::{ControllerError, FileJobController},
    model::{Job, JobEvent, JobOutcome, JobResult, LeaseCredentials},
};

/// Executes claimed jobs while holding and renewing a controller lease.
pub struct WorkerLoop {
    pub controller: Arc<FileJobController>,
    pub executor: WorkerExecutor,
    pub workspace_root: Root,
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
        loop {
            if cancel.is_cancelled() {
                return Ok(());
            }
            match self
                .controller
                .claim(&self.worker_id, &incarnation, lease)
                .await?
            {
                // A stale lease is scoped to one job: it was cancelled, expired or
                // fenced. `run_claim` has already stopped execution, so keep serving.
                // Every other failure, including a superseded worker, stays fatal.
                Some(job) => match self.run_claim(job, &cancel, lease).await {
                    Ok(()) | Err(ControllerError::StaleLease) => {}
                    Err(error) => return Err(error),
                },
                None => tokio::select! {
                    () = cancel.cancelled() => return Ok(()),
                    () = self.clock.sleep(Duration::from_millis(100)) => {},
                },
            }
        }
    }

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
