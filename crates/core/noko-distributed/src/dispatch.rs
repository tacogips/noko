//! Queue placed nodes and relay their remote lifecycle.
use crate::{
    controller::FileJobController,
    model::{JobRequest, JobResult, NodeRequest},
};
use chrono::{DateTime, Utc};
use noko_clock::Clock;
use noko_workflow::placement::validate_placement;
use serde_json::{Value, json};
use std::{future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;

/// Receives assignment, event gap, worker event, and artifact notifications.
pub trait RemoteEventSink: Send + Sync {
    fn emit(&self, kind: &str, payload: Value);
}
/// Checks durable cancellation proof without inheriting the caller's cancellation token.
pub trait StopProof: Send + Sync {
    fn proves_stopped(&self) -> Pin<Box<dyn Future<Output = Result<bool, String>> + Send + '_>>;
}
/// Placed-node dispatcher; the request's preflight target is preserved verbatim.
pub struct QueuedNodeExecutor {
    pub controller: Arc<FileJobController>,
    pub clock: Arc<dyn Clock>,
    pub events: Arc<dyn RemoteEventSink>,
    pub stop_proof: Arc<dyn StopProof>,
}
impl QueuedNodeExecutor {
    pub async fn execute(
        &self,
        request: NodeRequest,
        deadline: Option<DateTime<Utc>>,
        cancel: CancellationToken,
    ) -> Result<JobResult, String> {
        let deadline =
            deadline.unwrap_or_else(|| self.clock.now() + chrono::Duration::seconds(300));
        if deadline <= self.clock.now() {
            return Err("remote deadline must be in the future".into());
        }
        let mut placement = request.placement.clone();
        placement.exports.clone_from(&request.exports);
        validate_placement(&placement).map_err(|e| e.to_string())?;
        let id = request.execution_key.clone();
        self.controller
            .enqueue(&id, JobRequest::Typed(Box::new(request)))
            .await
            .map_err(|e| e.to_string())?;
        let result = self.poll(&id, deadline, &cancel).await;
        if result.is_err() {
            self.controller
                .cancel(&id)
                .await
                .map_err(|e| e.to_string())?;
            if cancel.is_cancelled() {
                let until = self.clock.now() + chrono::Duration::seconds(20);
                loop {
                    if self.clock.now() >= until {
                        return Err("remote cancellation has no proven worker stop".into());
                    }
                    let proven = tokio::select! {
                        result = self.stop_proof.proves_stopped() => result.unwrap_or(false),
                        () = self.clock.sleep_until(until) => false,
                    };
                    if proven {
                        break;
                    }
                    if self.clock.now() >= until {
                        return Err("remote cancellation has no proven worker stop".into());
                    }
                    self.clock.sleep(Duration::from_millis(100)).await;
                }
            }
        }
        result
    }
    async fn poll(
        &self,
        id: &str,
        deadline: DateTime<Utc>,
        cancel: &CancellationToken,
    ) -> Result<JobResult, String> {
        let mut next = 0;
        let mut assigned = false;
        loop {
            if cancel.is_cancelled() {
                return Err("remote execution cancelled".into());
            }
            if self.clock.now() >= deadline {
                return Err("remote execution deadline exceeded".into());
            }
            let jobs = self
                .controller
                .list_jobs()
                .await
                .map_err(|e| e.to_string())?;
            let job = jobs
                .into_iter()
                .find(|job| job.id == id)
                .ok_or("remote job missing")?;
            if !assigned && let Some(lease) = &job.lease {
                self.events
                    .emit("remote.assignment", json!({"workerId": lease.worker_id}));
                assigned = true;
            }
            if let Some(first) = job.events.first()
                && first.seq > next
            {
                self.events
                    .emit("remote.event_gap", json!({"from": next, "to": first.seq}));
                next = first.seq;
            }
            for event in job
                .events
                .iter()
                .filter(|event| event.seq >= next)
                .cloned()
                .collect::<Vec<_>>()
            {
                self.events.emit(&event.kind, event.payload);
                next = event.seq + 1;
            }
            if let Some(result) = job.result {
                for artifact in &result.artifacts {
                    self.events.emit(
                        "remote.artifact",
                        json!({"path": artifact.path, "digest": artifact.digest}),
                    );
                }
                return Ok(result);
            }
            if job.status.is_terminal() {
                return Err(format!("remote job ended: {:?}", job.status));
            }
            tokio::select! { () = cancel.cancelled() => return Err("remote execution cancelled".into()), () = self.clock.sleep(Duration::from_millis(100)) => {} }
        }
    }
}
