use std::sync::Arc;

use noko_orchestrator::{
    host::{BotHostLease, is_host_running},
    ids::DroneId,
    inbox::{InboxCommand, Placement, SendInstruction},
    launcher::BoxFuture,
    task_host_acceptance::TaskHostAcceptanceAdapter,
    task_pool::{IdleDrone, SchedulerError, TaskDroneHost},
};
use noko_tasks::{ClaimedWorkItem, TopicId, WorkItemId};

struct Host;
impl TaskDroneHost for Host {
    fn idle_drones<'a>(
        &'a self,
        _: &'a TopicId,
    ) -> BoxFuture<'a, Result<Vec<IdleDrone>, SchedulerError>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn dispatch<'a>(
        &'a self,
        _: DroneId,
        _: &'a ClaimedWorkItem,
        _: u64,
    ) -> BoxFuture<'a, Result<(), SchedulerError>> {
        Box::pin(async { Err(SchedulerError::Rejected("unused".into())) })
    }
}

#[tokio::test]
async fn acceptance_uses_durable_ledger_and_retains_host_lock() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().canonicalize().unwrap();
    let guard = BotHostLease::try_acquire(&path).unwrap().unwrap();
    let item = WorkItemId(uuid::Uuid::now_v7());
    let drone = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    let other = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    let command = InboxCommand::Send(SendInstruction {
        text: "synthetic task".into(),
        topic: None,
        workflow_hint: None,
        after: vec![],
        placement: Placement::Local,
        detach: true,
        cwd: None,
    });
    guard
        .accept_task_dispatch(&item, 4, drone, &command)
        .unwrap();
    let adapter = TaskHostAcceptanceAdapter::new(Arc::new(Host), guard.acceptance_reader());
    drop(guard);
    assert!(is_host_running(&path).unwrap());
    assert!(adapter.accepted(drone, &item, 4).await.unwrap());
    assert!(!adapter.accepted(drone, &item, 5).await.unwrap());
    assert!(adapter.accepted(other, &item, 4).await.is_err());
    drop(adapter);
    assert!(!is_host_running(&path).unwrap());
}
