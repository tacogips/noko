//! Durable direct dispatches, separate from the ordinary bot inbox.
use super::{HostDispatchCoordinator, HostError};
use crate::ids::DroneId;
use noko_tasks::{TopicId, WorkItemId};
use rusqlite::{OptionalExtension, params};

/// All inputs required to recover a directly accepted task attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirectTaskDispatch {
    pub item: WorkItemId,
    pub epoch: u64,
    pub drone: DroneId,
    pub topic: TopicId,
    pub token_limit: u64,
    pub payload: String,
}

impl HostDispatchCoordinator {
    /// Enumerate accepted dispatches for reconciliation with the task store.
    /// A ledger entry alone does not establish that the attempt is still active.
    pub fn direct_task_dispatches(
        &self,
        topic: &TopicId,
    ) -> Result<Vec<DirectTaskDispatch>, HostError> {
        let db = crate::db::open(&self.lock.path, self.lock.clock.as_ref())?;
        let mut statement = db.connection().prepare(
            "SELECT item, epoch FROM direct_task_dispatch WHERE topic=?1 ORDER BY item, epoch",
        )?;
        let keys = statement.query_map([topic.to_string()], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        let mut dispatches = Vec::new();
        for key in keys {
            let (item, epoch) = key?;
            let item = WorkItemId(
                item.parse()
                    .map_err(|_| HostError::DirectDispatch("invalid stored work item".into()))?,
            );
            let epoch = epoch
                .parse()
                .map_err(|_| HostError::DirectDispatch("invalid stored epoch".into()))?;
            let dispatch = self
                .direct_task_dispatch(&item, epoch)?
                .ok_or_else(|| HostError::DirectDispatch("accepted dispatch disappeared".into()))?;
            dispatches.push(dispatch);
        }
        Ok(dispatches)
    }

    /// Persist a direct dispatch without putting it in the bot inbox. Replays
    /// must match every field of the originally accepted attempt.
    pub fn accept_direct_task_dispatch(
        &self,
        dispatch: &DirectTaskDispatch,
    ) -> Result<(), HostError> {
        let limit = i64::try_from(dispatch.token_limit)
            .ok()
            .filter(|limit| *limit > 0)
            .ok_or_else(|| HostError::DirectDispatch("invalid token limit".into()))?;
        let mut db = crate::db::open(&self.lock.path, self.lock.clock.as_ref())?;
        db.with_transaction(noko_sqlitex::TransactionBehavior::Immediate, |tx| {
            let conn = tx.connection();
            let item = dispatch.item.0.to_string();
            let epoch = dispatch.epoch.to_string();
            let drone = dispatch.drone.to_string();
            let topic = dispatch.topic.to_string();
            conn.execute("INSERT INTO direct_task_dispatch(item,epoch,drone,topic,token_limit,payload) VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(item,epoch) DO NOTHING", params![item, epoch, drone, topic, limit, dispatch.payload])?;
            let stored: (String, String, i64, String) = conn.query_row("SELECT drone,topic,token_limit,payload FROM direct_task_dispatch WHERE item=?1 AND epoch=?2", params![item,epoch], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?)))?;
            if stored != (drone, topic, limit, dispatch.payload.clone()) {
                return Err(HostError::DirectDispatch("dispatch replay mismatch".into()));
            }
            Ok(())
        })
    }

    /// Recover a previously accepted attempt and its original budget.
    pub fn direct_task_dispatch(
        &self,
        item: &WorkItemId,
        epoch: u64,
    ) -> Result<Option<DirectTaskDispatch>, HostError> {
        let db = crate::db::open(&self.lock.path, self.lock.clock.as_ref())?;
        let row: Option<(String, String, i64, String)> = db.connection().query_row("SELECT drone,topic,token_limit,payload FROM direct_task_dispatch WHERE item=?1 AND epoch=?2", params![item.0.to_string(),epoch.to_string()], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?,row.get(3)?))).optional()?;
        row.map(|(drone, topic, limit, payload)| {
            Ok(DirectTaskDispatch {
                item: *item,
                epoch,
                drone: drone
                    .parse()
                    .map_err(|_| HostError::DirectDispatch("invalid stored drone".into()))?,
                topic: TopicId::parse(&topic)
                    .map_err(|_| HostError::DirectDispatch("invalid stored topic".into()))?,
                token_limit: u64::try_from(limit)
                    .map_err(|_| HostError::DirectDispatch("invalid stored token limit".into()))?,
                payload,
            })
        })
        .transpose()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::host::BotHostLease;

    #[test]
    fn dispatch_survives_host_restart_and_rejects_changed_replays() {
        let root = tempfile::tempdir().unwrap();
        let root = root.path().canonicalize().unwrap();
        let dispatch = DirectTaskDispatch {
            item: WorkItemId(uuid::Uuid::now_v7()),
            epoch: 1,
            drone: DroneId::new(),
            topic: TopicId::parse("topic:test").unwrap(),
            token_limit: 42,
            payload: "task payload".into(),
        };
        let mut host = BotHostLease::try_acquire(&root).unwrap().unwrap();
        let coordinator = host.take_topic_coordinator().unwrap();
        coordinator.accept_direct_task_dispatch(&dispatch).unwrap();
        coordinator.accept_direct_task_dispatch(&dispatch).unwrap();
        let mut mismatch = dispatch.clone();
        mismatch.token_limit += 1;
        assert!(coordinator.accept_direct_task_dispatch(&mismatch).is_err());
        drop(coordinator);
        drop(host);
        let mut host = BotHostLease::try_acquire(&root).unwrap().unwrap();
        let coordinator = host.take_topic_coordinator().unwrap();
        assert_eq!(
            coordinator
                .direct_task_dispatch(&dispatch.item, dispatch.epoch)
                .unwrap(),
            Some(dispatch.clone())
        );
        assert_eq!(
            coordinator.direct_task_dispatches(&dispatch.topic).unwrap(),
            vec![dispatch]
        );
        let reader = coordinator.acceptance_reader();
        assert!(
            reader
                .task_dispatch_accepted(&mismatch.item, mismatch.epoch, mismatch.drone)
                .unwrap()
        );
        assert!(
            !reader
                .task_dispatch_accepted(&mismatch.item, mismatch.epoch + 1, mismatch.drone)
                .unwrap()
        );
        assert!(
            reader
                .task_dispatch_accepted(&mismatch.item, mismatch.epoch, DroneId::new())
                .is_err()
        );
    }
}
