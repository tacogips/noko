use super::*;

#[test]
fn review_receipt_survives_rework_and_a_new_attempt() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let first = store.claim_next_task(request("worker")).unwrap().unwrap();
    let epoch = first.lease.attempt_epoch;
    approve_for_merge(&store, &work, epoch);
    store
        .record_merge_outcome(
            &work.id,
            epoch,
            MergeOutcome::Conflict {
                summary: "conflict".into(),
            },
        )
        .unwrap();
    let current = store.claim_next_task(request("other")).unwrap().unwrap();
    assert!(current.lease.attempt_epoch > epoch);
    let before = store.get_item(&work.id).unwrap().unwrap();
    drop(store);
    let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    store
        .submit_for_review(&work.id, "worker", epoch, bundle::proof(&work.id, epoch))
        .unwrap();
    assert_eq!(store.get_item(&work.id).unwrap().unwrap(), before);
    assert!(
        store
            .submit_for_review(&work.id, "impostor", epoch, bundle::proof(&work.id, epoch))
            .is_err()
    );
}

#[test]
fn discovery_snapshot_tracks_eligible_and_active_tasks() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    item(&store, "first", "primary", 1, &["src"]);
    item(&store, "conflict", "primary", 1, &["src"]);
    let before = store.discovery_task_snapshot(&topic()).unwrap();
    assert_eq!((before.claimable, before.active), (2, 0));
    assert_eq!(before.statuses, vec![KanbanStatus::Todo; 2]);
    store.claim_next_task(request("worker")).unwrap().unwrap();
    let after = store.discovery_task_snapshot(&topic()).unwrap();
    assert_eq!((after.claimable, after.active), (0, 1));
    assert!(after.statuses.contains(&KanbanStatus::Todo));
    assert!(after.statuses.contains(&KanbanStatus::InProgress));
    assert!(!after.integration_red);
}

#[test]
fn merge_rejects_unreviewed_candidate() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    approve_for_merge(&store, &work, claim.lease.attempt_epoch);
    store
        .record_merge_intent(noko_tasks::MergeIntentRecord {
            item: work.id,
            epoch: claim.lease.attempt_epoch,
            topic: topic(),
            base_sha: "base".into(),
            candidate_sha: "different".into(),
            patch_matches_reviewed: false,
        })
        .unwrap();
    assert!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::Merged {
                    new_tip_sha: "different".into()
                }
            )
            .is_err()
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::ApprovedForMerge
    );
}

#[test]
fn pending_dispatch_survives_restart_and_expiry() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    drop(store);
    let mut store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
    let outbox = TopicOutbox::for_test(topic());
    store.bind_outbox(&outbox).unwrap();
    let store = TestStore { store, outbox };
    assert!(
        store
            .expire_leases(&topic(), 100, outbox_token(&store))
            .unwrap()
            .is_empty()
    );
    assert!(store.claim_next_task(request("other")).unwrap().is_none());
    store
        .mark_dispatched(&work.id, "worker", claim.lease.attempt_epoch)
        .unwrap();
    assert_eq!(
        store
            .expire_leases(&topic(), 100, outbox_token(&store))
            .unwrap(),
        vec![work.id]
    );
}

fn outbox_token(store: &TestStore) -> OutboxDrainToken {
    store.outbox.drain(|_| Ok::<_, ()>(())).unwrap().unwrap()
}
