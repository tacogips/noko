use super::*;

#[test]
fn review_submission_survives_outbox_delivery_replay() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().join("tasks.sqlite"));
    let task = item(&store, "completion", "primary", 1, &[]);
    let claim = store.claim_next_task(request("drone")).unwrap().unwrap();
    let epoch = claim.lease.attempt_epoch;
    store.mark_dispatched(&task.id, "drone", epoch).unwrap();
    store.outbox.enqueue_fenced(&task.id, epoch, ()).unwrap();

    let first = store.outbox.drain_fenced(100, |_| {
        store.submit_for_review(&task.id, "drone", epoch, bundle::proof(&task.id, epoch))?;
        Err(noko_tasks::TaskError::InvalidInput(
            "simulated interruption".into(),
        ))
    });
    assert!(first.is_err());
    let submitted = store.get_item(&task.id).unwrap().unwrap();
    assert_eq!(submitted.status, KanbanStatus::PendingReview);
    assert!(store.outbox.enqueue_fenced(&task.id, epoch, ()).is_err());
    assert!(
        store
            .submit_for_review(&task.id, "other", epoch, bundle::proof(&task.id, epoch))
            .is_err()
    );
    assert!(
        store
            .submit_for_review(
                &task.id,
                "drone",
                epoch + 1,
                bundle::proof(&task.id, epoch + 1)
            )
            .is_err()
    );
    let token = store
        .outbox
        .drain_fenced(100, |_| {
            store.submit_for_review(&task.id, "drone", epoch, bundle::proof(&task.id, epoch))
        })
        .unwrap()
        .unwrap();
    drop(token);
    assert_eq!(store.get_item(&task.id).unwrap().unwrap(), submitted);
}

#[test]
fn durable_messages_preserve_task_and_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let mut store =
        SqliteTaskStore::open(&dir.path().join("tasks.sqlite"), Arc::new(SystemClock)).unwrap();
    let outbox = store
        .create_topic_outbox::<(noko_tasks::WorkItemId, u64)>(topic())
        .unwrap();
    store
        .create_topic(TopicConfig {
            id: topic(),
            kind: TopicKind::General,
            memory_id: "topic-fixture".into(),
            delegatable_tags: vec![],
            allow_delegate_nodes: None,
            sandbox_ceiling: TopicSandboxCeiling::default(),
            preferred_workflows: vec![],
            autonomous_pool: None,
        })
        .unwrap();
    store
        .create_topic_item(
            CreateWorkItem {
                kind: WorkItemKind::Topic,
                title: "anchor".into(),
                parent: None,
                status: KanbanStatus::Todo,
            },
            &topic(),
        )
        .unwrap();
    let task = item(&store, "completion", "primary", 1, &[]);
    let claim = store.claim_next_task(request("drone")).unwrap().unwrap();
    let epoch = claim.lease.attempt_epoch;
    store.mark_dispatched(&task.id, "drone", epoch).unwrap();
    outbox
        .enqueue_fenced(&task.id, epoch, (task.id, epoch))
        .unwrap();
    let mut delivered = Vec::new();
    let token = outbox
        .drain_fenced(100, |message| {
            delivered.push(*message);
            Ok(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(delivered, [(task.id, epoch)]);
    drop(token);
    assert!(
        outbox
            .enqueue_fenced(&task.id, epoch, (task.id, epoch))
            .is_err()
    );
}

#[test]
fn durable_outbox_cannot_use_fixture_operations() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().join("tasks.sqlite"));
    assert_eq!(store.outbox.enqueue(()), Err(()));
    assert!(store.outbox.drain(|_| Ok::<_, ()>(())).unwrap().is_none());
}

#[test]
fn claimed_but_undispatched_attempt_is_not_fenced_or_reaped() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().join("tasks.sqlite"));
    let task = item(&store, "claimed", "primary", 1, &[]);
    let claim = store.claim_next_task(request("drone")).unwrap().unwrap();
    let token = store.outbox.drain_fenced(100, |_| Ok(())).unwrap().unwrap();
    assert!(
        store
            .expire_leases(&topic(), 100, token)
            .unwrap()
            .is_empty()
    );
    store
        .outbox
        .enqueue_fenced(&task.id, claim.lease.attempt_epoch, ())
        .unwrap();
    store
        .mark_dispatched(&task.id, "drone", claim.lease.attempt_epoch)
        .unwrap();
    let token = store.outbox.drain_fenced(100, |_| Ok(())).unwrap().unwrap();
    assert_eq!(
        store.expire_leases(&topic(), 100, token).unwrap(),
        vec![task.id]
    );
}

#[test]
fn authority_is_exclusive_across_store_instances_and_outlives_store() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("tasks.sqlite");
    let mut first = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let outbox = first.create_topic_outbox::<()>(topic()).unwrap();
    let mut second = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    assert!(matches!(
        second.create_topic_outbox::<()>(topic()),
        Err(noko_tasks::TaskError::OutboxAuthorityHeld)
    ));
    drop(first);
    assert!(matches!(
        second.create_topic_outbox::<()>(topic()),
        Err(noko_tasks::TaskError::OutboxAuthorityHeld)
    ));
    drop(outbox);
    assert!(second.create_topic_outbox::<()>(topic()).is_ok());
}

#[cfg(unix)]
#[test]
fn authority_rejects_symlinks_and_hard_links() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("tasks.sqlite");
    let mut first = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let _outbox = first.create_topic_outbox::<()>(topic()).unwrap();
    let alias = dir.path().join("alias.sqlite");
    symlink(&path, &alias).unwrap();
    assert!(SqliteTaskStore::open(&alias, Arc::new(SystemClock)).is_err());
    let hard_link = dir.path().join("hard-link.sqlite");
    std::fs::hard_link(&path, &hard_link).unwrap();
    assert!(matches!(
        SqliteTaskStore::open(&hard_link, Arc::new(SystemClock)),
        Err(noko_tasks::TaskError::InvalidInput(_))
    ));
}

#[test]
fn fenced_drain_without_database_preserves_messages() {
    let outbox = noko_tasks::TopicOutbox::for_test(topic());
    outbox.enqueue(7).unwrap();
    let mut delivered = Vec::new();
    assert!(
        outbox
            .drain_fenced(100, |message| {
                delivered.push(*message);
                Ok(())
            })
            .is_err()
    );
    assert!(delivered.is_empty());
    let token = outbox
        .drain(|message| {
            delivered.push(*message);
            Ok::<_, ()>(())
        })
        .unwrap();
    assert!(token.is_some());
    assert_eq!(delivered, vec![7]);
}

#[test]
fn durable_outbox_rejects_old_attempt_after_drain() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("tasks.sqlite");
    let store = setup(&path);
    let task = item(&store, "fenced task", "primary", 1, &[]);
    let claim = store
        .claim_next_task(request("synthetic-drone"))
        .unwrap()
        .unwrap();
    let epoch = claim.lease.attempt_epoch;
    store
        .mark_dispatched(&task.id, "synthetic-drone", epoch)
        .unwrap();
    store.outbox.enqueue_fenced(&task.id, epoch, ()).unwrap();
    let token = store.outbox.drain_fenced(100, |_| Ok(())).unwrap().unwrap();
    drop(token);
    drop(store);

    let mut reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let outbox = reopened.create_topic_outbox::<()>(topic()).unwrap();
    for stale_epoch in [epoch, epoch - 1] {
        let error = outbox
            .enqueue_fenced(&task.id, stale_epoch, ())
            .unwrap_err();
        assert!(
            matches!(error, noko_tasks::TaskError::InvalidInput(message) if message == "stale outbox producer epoch")
        );
    }
    let token = outbox.drain_fenced(100, |_| Ok(())).unwrap().unwrap();
    assert_eq!(
        reopened.expire_leases(&topic(), 100, token).unwrap(),
        vec![task.id]
    );
    let retry = reopened
        .claim_next_task(request("retry-drone"))
        .unwrap()
        .unwrap();
    assert!(retry.lease.attempt_epoch > epoch);
    drop(outbox);
    drop(reopened);

    let mut reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let outbox = reopened.create_topic_outbox::<()>(topic()).unwrap();
    outbox
        .enqueue_fenced(&task.id, retry.lease.attempt_epoch, ())
        .unwrap();
    let mut delivered = 0;
    let _token = outbox
        .drain_fenced(100, |_| {
            delivered += 1;
            Ok(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(delivered, 1);
}

#[test]
fn drain_fences_only_expired_attempts_and_limits_reap_time() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().join("tasks.sqlite"));
    let healthy = item(&store, "healthy", "primary", 2, &["healthy"]);
    let expired = item(&store, "expired", "primary", 1, &["expired"]);
    let mut healthy_request = request("healthy-drone");
    healthy_request.leased_until_ms = 1_000;
    let healthy_claim = store.claim_next_task(healthy_request).unwrap().unwrap();
    let expired_claim = store
        .claim_next_task(request("expired-drone"))
        .unwrap()
        .unwrap();
    assert_eq!(healthy_claim.item.id, healthy.id);
    assert_eq!(expired_claim.item.id, expired.id);
    store
        .mark_dispatched(
            &healthy.id,
            "healthy-drone",
            healthy_claim.lease.attempt_epoch,
        )
        .unwrap();
    store
        .mark_dispatched(
            &expired.id,
            "expired-drone",
            expired_claim.lease.attempt_epoch,
        )
        .unwrap();
    let token = store.outbox.drain_fenced(100, |_| Ok(())).unwrap().unwrap();
    assert!(store.expire_leases(&topic(), 101, token).is_err());
    store
        .outbox
        .enqueue_fenced(&healthy.id, healthy_claim.lease.attempt_epoch, ())
        .unwrap();
    assert!(
        store
            .outbox
            .enqueue_fenced(&expired.id, expired_claim.lease.attempt_epoch, ())
            .is_err()
    );
}

#[test]
fn queued_payload_survives_store_restart() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("tasks.sqlite");
    let store = setup(&path);
    let task = item(&store, "durable task", "primary", 1, &[]);
    let claim = store
        .claim_next_task(request("synthetic-drone"))
        .unwrap()
        .unwrap();
    store
        .outbox
        .enqueue_fenced(&task.id, claim.lease.attempt_epoch, ())
        .unwrap();
    drop(store);
    let mut reopened = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let outbox = reopened.create_topic_outbox::<()>(topic()).unwrap();
    let mut delivered = 0;
    let _token = outbox
        .drain_fenced(100, |_| {
            delivered += 1;
            Ok(())
        })
        .unwrap()
        .unwrap();
    assert_eq!(delivered, 1);
}
