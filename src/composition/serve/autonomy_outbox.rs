//! Serve-owned topic outboxes for autonomous producers and lease recovery.
use std::collections::HashMap;
use std::sync::Arc;

use noko_tasks::{SqliteTaskStore, TaskError, TopicId, TopicOutbox};

/// Construct exactly one outbox for each enabled topic before sharing the store.
/// A store-scoped advisory lock prevents another instance from creating an
/// authority concurrently. Delivery is at least once, so consumers must handle
/// repeated messages idempotently.
pub fn create_topic_outboxes<T>(
    store: &mut SqliteTaskStore,
    enabled_topics: impl IntoIterator<Item = TopicId>,
) -> Result<HashMap<TopicId, Arc<TopicOutbox<T>>>, TaskError> {
    let mut outboxes = HashMap::new();
    for topic in enabled_topics {
        let outbox = store.create_topic_outbox(topic.clone())?;
        outboxes.insert(topic, Arc::new(outbox));
    }
    Ok(outboxes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_clock::SystemClock;
    use noko_tasks::TaskStore;

    #[test]
    fn rejects_duplicate_topics() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap();
        let topic = TopicId::new("topic:one").unwrap();
        assert!(create_topic_outboxes::<()>(&mut store, [topic.clone(), topic]).is_err());
    }

    #[test]
    fn each_topic_accepts_only_its_own_token() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = SqliteTaskStore::open(
            &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
            Arc::new(SystemClock),
        )
        .unwrap();
        let first = TopicId::new("topic:first").unwrap();
        let second = TopicId::new("topic:second").unwrap();
        let outboxes =
            create_topic_outboxes::<()>(&mut store, [first.clone(), second.clone()]).unwrap();
        let token = outboxes[&first]
            .drain_fenced(1, |_| Ok(()))
            .unwrap()
            .unwrap();
        assert!(store.expire_leases(&second, 1, token).is_err());
        for topic in [&first, &second] {
            let token = outboxes[topic]
                .drain_fenced(1, |_| Ok(()))
                .unwrap()
                .unwrap();
            assert!(store.expire_leases(topic, 1, token).unwrap().is_empty());
        }
    }
}
