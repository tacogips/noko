//! Bind task dispatch reconciliation to the durable host acceptance ledger.
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};

use noko_tasks::{ClaimedWorkItem, TopicId, WorkItemId};

use crate::{
    host::HostAcceptanceReader,
    ids::DroneId,
    launcher::BoxFuture,
    task_pool::{IdleDrone, SchedulerError, TaskDroneHost},
};

/// Delegates execution to a host while using its exclusive lease's ledger for recovery.
pub struct TaskHostAcceptanceAdapter {
    host: Arc<dyn TaskDroneHost>,
    reader: HostAcceptanceReader,
}

impl TaskHostAcceptanceAdapter {
    #[must_use]
    pub fn new(host: Arc<dyn TaskDroneHost>, reader: HostAcceptanceReader) -> Self {
        Self { host, reader }
    }
}

impl TaskDroneHost for TaskHostAcceptanceAdapter {
    fn integration_base(&self) -> Result<PathBuf, SchedulerError> {
        self.host.integration_base()
    }

    fn bundle_quarantine_root(&self) -> Result<PathBuf, SchedulerError> {
        self.host.bundle_quarantine_root()
    }

    fn validate_review_bundle<'a>(
        &'a self,
        bundle: &'a Path,
        head_sha: &'a str,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        self.host.validate_review_bundle(bundle, head_sha)
    }

    fn idle_drones<'a>(
        &'a self,
        topic: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        self.host.idle_drones(topic)
    }

    fn accepted<'a>(
        &'a self,
        drone: DroneId,
        item: &'a WorkItemId,
        epoch: u64,
    ) -> BoxFuture<'a, Result<bool, SchedulerError>> {
        let reader = self.reader.clone();
        let item = *item;
        Box::pin(async move {
            tokio::task::spawn_blocking(move || reader.task_dispatch_accepted(&item, epoch, drone))
                .await
                .map_err(|e| SchedulerError::Host(e.to_string()))?
                .map_err(|e| SchedulerError::Host(e.to_string()))
        })
    }

    fn dispatch<'a>(
        &'a self,
        drone: DroneId,
        claim: &'a ClaimedWorkItem,
        token_limit: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        self.host.dispatch(drone, claim, token_limit)
    }
}
