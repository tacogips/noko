use noko_tasks::{SqliteTaskStore, TaskStore, TopicId, TopicOutbox};
use std::sync::Arc;

fn topic() -> TopicId {
    TopicId::new("topic:fixture").unwrap()
}

#[test]
fn topic_outbox_drains_before_issuing_a_fenced_token() {
    let outbox = TopicOutbox::for_test(topic());
    outbox.enqueue(7).unwrap();
    assert!(outbox.drain(|_| Err::<(), _>("delivery failed")).is_err());
    let mut delivered = Vec::new();
    let token = outbox
        .drain(|message| {
            delivered.push(*message);
            Ok::<_, ()>(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(delivered, vec![7]);
    assert_eq!(outbox.enqueue(8), Err(8));
    assert!(outbox.drain(|_| Ok::<_, ()>(())).unwrap().is_none());
    drop(token);
    outbox.enqueue(8).unwrap();
}

#[test]
fn unbound_store_rejects_a_drain_token_for_the_same_topic() {
    let dir = tempfile::tempdir().unwrap();
    let store = SqliteTaskStore::open(
        &dir.path().join("tasks.sqlite"),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let outbox = TopicOutbox::<()>::for_test(topic());
    let token = outbox.drain(|_| Ok::<_, ()>(())).unwrap().unwrap();

    assert!(store.expire_leases(&topic(), 100, token).is_err());
}

#[test]
fn bound_store_rejects_token_from_another_outbox_for_the_same_topic() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = SqliteTaskStore::open(
        &dir.path().join("tasks.sqlite"),
        Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let bound = TopicOutbox::<()>::for_test(topic());
    let foreign = TopicOutbox::<()>::for_test(topic());
    store.bind_outbox(&bound).unwrap();

    let token = foreign.drain(|_| Ok::<_, ()>(())).unwrap().unwrap();
    assert!(store.expire_leases(&topic(), 100, token).is_err());
    let token = bound.drain(|_| Ok::<_, ()>(())).unwrap().unwrap();
    assert!(store.expire_leases(&topic(), 100, token).is_ok());
}
