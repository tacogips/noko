#[path = "../../src/composition/serve/autonomy_outbox.rs"]
mod autonomy_outbox;

#[test]
fn enabled_topics_receive_distinct_authorities() {
    let dir = tempfile::tempdir().unwrap();
    let mut store = noko_tasks::SqliteTaskStore::open(
        &dir.path().canonicalize().unwrap().join("tasks.sqlite"),
        std::sync::Arc::new(noko_clock::SystemClock),
    )
    .unwrap();
    let first = noko_tasks::TopicId::new("topic:first").unwrap();
    let second = noko_tasks::TopicId::new("topic:second").unwrap();
    let outboxes =
        autonomy_outbox::create_topic_outboxes::<()>(&mut store, [first, second]).unwrap();
    assert_eq!(outboxes.len(), 2);
}
