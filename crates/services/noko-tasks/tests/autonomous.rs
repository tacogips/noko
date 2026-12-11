#[path = "support/bundle.rs"]
mod bundle;
use noko_clock::SystemClock;
use noko_tasks::{
    ClaimTaskRequest, CreateWorkItem, DiscoveredItemRequest, KanbanStatus, MergeOutcome,
    OutboxDrainToken, SqliteTaskStore, TaskScheduling, TaskStore, TopicConfig, TopicId, TopicKind,
    TopicOutbox, TopicSandboxCeiling, WorkItem, WorkItemKind,
};
use std::sync::{Arc, Barrier};

fn topic() -> TopicId {
    TopicId::new("topic:fixture").unwrap()
}
struct TestStore {
    store: SqliteTaskStore,
    outbox: TopicOutbox<()>,
}
impl std::ops::Deref for TestStore {
    type Target = SqliteTaskStore;
    fn deref(&self) -> &Self::Target {
        &self.store
    }
}
fn setup(path: &std::path::Path) -> TestStore {
    let mut store = SqliteTaskStore::open(path, Arc::new(SystemClock)).unwrap();
    let outbox = store.create_topic_outbox(topic()).unwrap();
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
    TestStore { store, outbox }
}
fn item(
    store: &SqliteTaskStore,
    title: &str,
    category: &str,
    priority: i64,
    zones: &[&str],
) -> WorkItem {
    let item = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: title.into(),
            parent: Some(store.find_topic_item(&topic()).unwrap().unwrap().id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    store
        .configure_task(
            &item.id,
            TaskScheduling {
                topic: topic(),
                repo_id: "repo".into(),
                category: category.into(),
                priority,
                depends_on: vec![],
                conflict_zones: zones.iter().map(|z| (*z).into()).collect(),
                approved: true,
                max_attempts: 3,
                max_merge_failures: 2,
            },
        )
        .unwrap();
    item
}
fn request(drone: &str) -> ClaimTaskRequest {
    ClaimTaskRequest {
        topic: topic(),
        drone_id: drone.into(),
        primary_categories: vec!["primary".into()],
        fallback_categories: vec!["fallback".into()],
        current_slots: 10,
        integration_red: false,
        tasks_submitted: 0,
        retire_after_tasks: 10,
        tasks_completed: 0,
        max_tasks: 10,
        token_budget_exhausted: false,
        leased_until_ms: 100,
    }
}
fn token(store: &TestStore, cutoff: i64) -> OutboxDrainToken {
    store
        .outbox
        .drain_fenced(cutoff, |_| Ok(()))
        .unwrap()
        .unwrap()
}

#[test]
fn review_rejects_cross_item_proof_and_preserves_priority_and_conflict_locks() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let _fallback = item(&store, "fallback", "fallback", 100, &["other"]);
    let low = item(&store, "low", "primary", 1, &["src"]);
    let high = item(&store, "high", "primary", 2, &["src/core"]);
    let claim = store.claim_next_task(request("drone-a")).unwrap().unwrap();
    assert_eq!(claim.item.id, high.id);
    assert!(!claim.fallback);
    store
        .mark_dispatched(&high.id, "drone-a", claim.lease.attempt_epoch)
        .unwrap();
    let error = store
        .submit_for_review(
            &high.id,
            "drone-a",
            claim.lease.attempt_epoch,
            bundle::proof(&low.id, claim.lease.attempt_epoch),
        )
        .unwrap_err();
    assert!(matches!(error, noko_tasks::TaskError::InvalidInput(message)
        if message == "bundle proof does not match task lease"));
    assert!(
        store
            .submit_for_review(
                &high.id,
                "drone-a",
                claim.lease.attempt_epoch,
                bundle::proof(&high.id, claim.lease.attempt_epoch + 1)
            )
            .is_err()
    );
    store
        .submit_for_review(
            &high.id,
            "drone-a",
            claim.lease.attempt_epoch,
            bundle::proof(&high.id, claim.lease.attempt_epoch),
        )
        .unwrap();
    let next = store.claim_next_task(request("drone-b")).unwrap().unwrap();
    assert!(next.fallback);
    assert_ne!(next.item.id, low.id);
    assert_eq!(
        store.get_item(&high.id).unwrap().unwrap().status,
        KanbanStatus::PendingReview
    );
}

#[test]
fn lease_expiry_renewal_fencing_and_compensation() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let first = store.claim_next_task(request("one")).unwrap().unwrap();
    store
        .release_claim(&work.id, "one", first.lease.attempt_epoch)
        .unwrap();
    let second = store.claim_next_task(request("two")).unwrap().unwrap();
    assert!(second.lease.attempt_epoch > first.lease.attempt_epoch);
    assert!(
        store
            .renew_lease(&work.id, "one", first.lease.attempt_epoch, 200)
            .is_err()
    );
    assert!(
        store
            .submit_for_review(
                &work.id,
                "one",
                first.lease.attempt_epoch,
                bundle::proof(&work.id, first.lease.attempt_epoch)
            )
            .is_err()
    );
    store
        .renew_lease(&work.id, "two", second.lease.attempt_epoch, 200)
        .unwrap();
    store
        .mark_dispatched(&work.id, "two", second.lease.attempt_epoch)
        .unwrap();
    assert!(
        store
            .expire_leases(&topic(), 100, token(&store, 100))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        store
            .expire_leases(&topic(), 200, token(&store, 200))
            .unwrap(),
        vec![work.id]
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::Todo
    );
    let third = store.claim_next_task(request("three")).unwrap().unwrap();
    assert!(third.lease.attempt_epoch > second.lease.attempt_epoch);
}

#[test]
fn review_rejects_proof_from_previous_epoch_of_same_item() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let first = store.claim_next_task(request("one")).unwrap().unwrap();
    let stale_proof = bundle::proof(&work.id, first.lease.attempt_epoch);
    store
        .release_claim(&work.id, "one", first.lease.attempt_epoch)
        .unwrap();
    let current = store.claim_next_task(request("two")).unwrap().unwrap();
    assert!(current.lease.attempt_epoch > first.lease.attempt_epoch);
    store
        .mark_dispatched(&work.id, "two", current.lease.attempt_epoch)
        .unwrap();

    let error = store
        .submit_for_review(&work.id, "two", current.lease.attempt_epoch, stale_proof)
        .unwrap_err();
    assert!(matches!(error, noko_tasks::TaskError::InvalidInput(message)
        if message == "bundle proof does not match task lease"));
    store
        .submit_for_review(
            &work.id,
            "two",
            current.lease.attempt_epoch,
            bundle::proof(&work.id, current.lease.attempt_epoch),
        )
        .unwrap();
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::PendingReview
    );
}

#[test]
fn independent_connections_race_to_claim_once() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let barrier = Arc::new(Barrier::new(2));
    let handles: Vec<_> = (0..2)
        .map(|i| {
            let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                barrier.wait();
                store
                    .claim_next_task(request(&format!("drone-{i}")))
                    .unwrap()
            })
        })
        .collect();
    let claims: Vec<_> = handles
        .into_iter()
        .filter_map(|h| h.join().unwrap())
        .collect();
    assert_eq!(claims.len(), 1);
    assert_eq!(claims[0].item.id, work.id);
}

#[test]
fn discovery_is_unapproved_and_structurally_deduplicated() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let parent = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Project,
            title: "parent".into(),
            parent: Some(store.find_topic_item(&topic()).unwrap().unwrap().id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let req = DiscoveredItemRequest {
        topic: topic(),
        parent: parent.id,
        repo_id: "repo".into(),
        category: "primary".into(),
        title: "Fix issue".into(),
        test_id: "test-example".into(),
        spec_ref: Some("spec.example".into()),
        failure_class: "assertion".into(),
        excerpt: "synthetic".into(),
        cycle: 1,
        drone_id: "discovery".into(),
        max_attempts: 3,
        max_merge_failures: 2,
    };
    let found = store.file_discovered_item(req.clone()).unwrap().unwrap();
    assert_eq!(found.status, KanbanStatus::Proposed);
    let mut duplicate = req;
    duplicate.title = "Different wording".into();
    duplicate.cycle = 2;
    assert!(
        store
            .file_discovered_item(duplicate.clone())
            .unwrap()
            .is_none()
    );
    duplicate.parent = noko_tasks::WorkItemId(uuid::Uuid::new_v4());
    assert!(store.file_discovered_item(duplicate).is_err());
    assert!(store.claim_next_task(request("worker")).unwrap().is_none());
    assert!(
        store
            .approve_proposed_item(&found.id, vec!["../invalid".into()], "digest")
            .is_err()
    );
    store
        .approve_proposed_item(&found.id, vec!["src".into()], "digest")
        .unwrap();
    assert_eq!(
        store
            .claim_next_task(request("worker"))
            .unwrap()
            .unwrap()
            .item
            .id,
        found.id
    );
    assert!(
        store
            .approve_proposed_item(&found.id, vec![], "digest")
            .is_err()
    );
}

#[test]
fn merge_rejects_stale_epoch() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    approve_for_merge(&store, &work, claim.lease.attempt_epoch);
    assert!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch + 1,
                MergeOutcome::Conflict {
                    summary: "conflict".into()
                }
            )
            .is_err()
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::ApprovedForMerge
    );
    assert!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::StaleBase {
                    current_tip_sha: "other".into()
                }
            )
            .is_ok()
    );
}

#[test]
fn cancellation_rejects_intent_and_rereview_clears_approval() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    let epoch = claim.lease.attempt_epoch;
    approve_for_merge(&store, &work, epoch);
    record_intent(&store, &work, epoch);
    assert_eq!(
        store
            .record_merge_outcome(&work.id, epoch, MergeOutcome::NeedsReReview)
            .unwrap(),
        KanbanStatus::PendingReview
    );
    assert!(store.reviewed_sha(&work.id, epoch).is_err());
    assert!(store.get_merge_intent(&topic()).unwrap().is_none());
    store
        .claim_next_review(&topic(), "reviewer", i64::MAX)
        .unwrap()
        .unwrap();
    store
        .record_review_outcome(
            &work.id,
            epoch,
            "reviewer",
            noko_tasks::ReviewVerdict {
                passed: true,
                diff_within_zones: true,
                writes_workspace: false,
            },
        )
        .unwrap();
    record_intent(&store, &work, epoch);
    let current = store.get_item(&work.id).unwrap().unwrap();
    assert!(
        store
            .set_status(&work.id, KanbanStatus::Cancelled, current.revision)
            .is_err()
    );
    assert!(store.get_merge_intent(&topic()).unwrap().is_some());
    store.abort_merge_intent(&work.id, epoch).unwrap();
    store
        .set_status(&work.id, KanbanStatus::Cancelled, current.revision)
        .unwrap();
    assert!(store.get_merge_intent(&topic()).unwrap().is_none());
    assert!(store.reviewed_sha(&work.id, epoch).is_err());
}

#[test]
fn claim_policy_denials_and_expiry_retry_cap() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let mut red = request("worker");
    red.integration_red = true;
    assert!(store.claim_next_task(red).unwrap().is_none());
    let mut no_slots = request("worker");
    no_slots.current_slots = 0;
    assert!(store.claim_next_task(no_slots).unwrap().is_none());
    let mut exhausted = request("worker");
    exhausted.token_budget_exhausted = true;
    assert!(store.claim_next_task(exhausted).unwrap().is_none());
    for attempt in 0..3 {
        let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
        assert_eq!(claim.item.id, work.id);
        store
            .mark_dispatched(&work.id, "worker", claim.lease.attempt_epoch)
            .unwrap();
        assert_eq!(
            store
                .expire_leases(&topic(), 100, token(&store, 100))
                .unwrap(),
            vec![work.id]
        );
        assert_eq!(
            store.get_item(&work.id).unwrap().unwrap().status,
            if attempt == 2 {
                KanbanStatus::Blocked
            } else {
                KanbanStatus::Todo
            }
        );
    }
    assert!(store.claim_next_task(request("worker")).unwrap().is_none());
}

#[test]
fn merge_failures_retry_then_block_at_cap() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    for expected in [KanbanStatus::Todo, KanbanStatus::Blocked] {
        let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
        approve_for_merge(&store, &work, claim.lease.attempt_epoch);
        assert_eq!(
            store
                .record_merge_outcome(
                    &work.id,
                    claim.lease.attempt_epoch,
                    MergeOutcome::Conflict {
                        summary: "conflict".into()
                    }
                )
                .unwrap(),
            expected
        );
    }
    assert!(store.claim_next_task(request("worker")).unwrap().is_none());
}

fn approve_for_merge(store: &SqliteTaskStore, work: &WorkItem, epoch: u64) {
    store
        .submit_for_review(&work.id, "worker", epoch, bundle::proof(&work.id, epoch))
        .unwrap();
    let claim = store
        .claim_next_review(&topic(), "reviewer", i64::MAX)
        .unwrap()
        .unwrap();
    assert_eq!(claim.item.id, work.id);
    store
        .record_review_outcome(
            &work.id,
            epoch,
            "reviewer",
            noko_tasks::ReviewVerdict {
                passed: true,
                diff_within_zones: true,
                writes_workspace: false,
            },
        )
        .unwrap();
}
fn record_intent(store: &SqliteTaskStore, work: &WorkItem, epoch: u64) {
    store
        .record_merge_intent(noko_tasks::MergeIntentRecord {
            item: work.id,
            epoch,
            topic: topic(),
            base_sha: "base".into(),
            candidate_sha: bundle::fixture().1.into(),
            patch_matches_reviewed: false,
        })
        .unwrap();
}

fn merge_counters(path: &std::path::Path, work: &WorkItem) -> (u32, u32) {
    let db = rusqlite::Connection::open(path).unwrap();
    db.query_row(
        "SELECT merge_failures, rebase_retries FROM autonomous_tasks WHERE item_id=?1",
        [work.id.0.to_string()],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .unwrap()
}

#[test]
fn stale_base_preserves_approved_and_merge_failures() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    approve_for_merge(&store, &work, claim.lease.attempt_epoch);
    let before = merge_counters(&path, &work);
    assert_eq!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::StaleBase {
                    current_tip_sha: bundle::fixture().1.into()
                }
            )
            .unwrap(),
        KanbanStatus::ApprovedForMerge
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::ApprovedForMerge
    );
    assert_eq!(merge_counters(&path, &work), (before.0, before.1 + 1));
}

#[test]
fn merged_then_regression_passed_completes_task() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    approve_for_merge(&store, &work, claim.lease.attempt_epoch);
    record_intent(&store, &work, claim.lease.attempt_epoch);
    assert_eq!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::Merged {
                    new_tip_sha: bundle::fixture().1.into()
                }
            )
            .unwrap(),
        KanbanStatus::VerifyingIntegration
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::VerifyingIntegration
    );
    assert_eq!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::RegressionPassed
            )
            .unwrap(),
        KanbanStatus::Done
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::Done
    );
    let db = rusqlite::Connection::open(&path).unwrap();
    let (red, last_green, pending): (bool, String, Option<String>) = db
        .query_row(
            "SELECT red,last_green_sha,pending_sha FROM integration_state WHERE topic=?1",
            [topic().as_str()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert!(!red);
    assert_eq!(last_green, bundle::fixture().1);
    assert_eq!(pending, None);
}

#[test]
fn regression_failure_retries_then_blocks_on_exhaustion() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    for (count, expected) in [(1, KanbanStatus::Todo), (2, KanbanStatus::Blocked)] {
        let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
        approve_for_merge(&store, &work, claim.lease.attempt_epoch);
        record_intent(&store, &work, claim.lease.attempt_epoch);
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::Merged {
                    new_tip_sha: bundle::fixture().1.into(),
                },
            )
            .unwrap();
        assert_eq!(
            store
                .record_merge_outcome(
                    &work.id,
                    claim.lease.attempt_epoch,
                    MergeOutcome::RegressionFailed {
                        revert_sha: "revert".into()
                    }
                )
                .unwrap(),
            expected
        );
        assert_eq!(store.get_item(&work.id).unwrap().unwrap().status, expected);
        assert_eq!(merge_counters(&path, &work).0, count);
        assert!(
            store
                .claim_next_task(request("another-worker"))
                .unwrap()
                .is_none()
        );
        let db = rusqlite::Connection::open(&path).unwrap();
        let red: bool = db
            .query_row(
                "SELECT red FROM integration_state WHERE topic=?1",
                [topic().as_str()],
                |r| r.get(0),
            )
            .unwrap();
        assert!(red);
        assert!(store.integration_state(&topic()).unwrap().unwrap().red);
        assert!(store.clear_integration_red(&topic(), "").is_err());
        store
            .clear_integration_red(&topic(), "verified-revert")
            .unwrap();
        let state = store.integration_state(&topic()).unwrap().unwrap();
        assert!(!state.red);
        assert_eq!(state.last_green_sha.as_deref(), Some("verified-revert"));
        assert!(
            store
                .clear_integration_red(&topic(), "verified-revert")
                .is_err()
        );
    }
}

#[test]
fn merge_outcome_rejects_invalid_current_status() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let work = item(&store, "work", "primary", 1, &["src"]);
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    assert!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::Merged {
                    new_tip_sha: bundle::fixture().1.into()
                }
            )
            .is_err()
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::InProgress
    );
    approve_for_merge(&store, &work, claim.lease.attempt_epoch);
    assert!(
        store
            .record_merge_outcome(
                &work.id,
                claim.lease.attempt_epoch,
                MergeOutcome::RegressionPassed
            )
            .is_err()
    );
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::ApprovedForMerge
    );
    assert_eq!(merge_counters(&path, &work), (0, 0));
}

#[test]
fn empty_conflict_zones_lock_whole_repo_in_both_directions() {
    for (active_zones, candidate_zones) in [(&[][..], &["src"][..]), (&["src"][..], &[][..])] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
        let store = setup(&path);
        let active = item(&store, "active", "primary", 3, active_zones);
        let blocked = item(&store, "blocked", "primary", 2, candidate_zones);
        let other = item(&store, "other repo", "primary", 1, candidate_zones);
        let db = rusqlite::Connection::open(&path).unwrap();
        db.execute(
            "UPDATE autonomous_tasks SET repo_id='other' WHERE item_id=?1",
            [other.id.0.to_string()],
        )
        .unwrap();
        drop(db);
        assert_eq!(
            store
                .claim_next_task(request("one"))
                .unwrap()
                .unwrap()
                .item
                .id,
            active.id
        );
        assert_eq!(
            store
                .claim_next_task(request("two"))
                .unwrap()
                .unwrap()
                .item
                .id,
            other.id
        );
        assert!(store.claim_next_task(request("three")).unwrap().is_none());
        assert_eq!(
            store.get_item(&blocked.id).unwrap().unwrap().status,
            KanbanStatus::Todo
        );
    }
}

#[test]
fn dependency_must_be_done_before_claim() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let dependency = store
        .create_item(CreateWorkItem {
            kind: WorkItemKind::Task,
            title: "dependency".into(),
            parent: Some(store.find_topic_item(&topic()).unwrap().unwrap().id),
            status: KanbanStatus::Todo,
        })
        .unwrap();
    let work = item(&store, "dependent", "primary", 1, &["src"]);
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute(
        "UPDATE autonomous_tasks SET deps=?1 WHERE item_id=?2",
        rusqlite::params![
            serde_json::to_string(&vec![dependency.id]).unwrap(),
            work.id.0.to_string()
        ],
    )
    .unwrap();
    assert!(store.claim_next_task(request("worker")).unwrap().is_none());
    db.execute(
        "UPDATE work_items SET status='\"Done\"' WHERE id=?1",
        [dependency.id.0.to_string()],
    )
    .unwrap();
    assert_eq!(
        store
            .claim_next_task(request("worker"))
            .unwrap()
            .unwrap()
            .item
            .id,
        work.id
    );
}

#[test]
fn retirement_and_max_tasks_gate_claims() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let mut retired = request("worker");
    retired.tasks_submitted = retired.retire_after_tasks;
    assert!(store.claim_next_task(retired).unwrap().is_none());
    let mut completed = request("worker");
    completed.tasks_completed = completed.max_tasks;
    assert!(store.claim_next_task(completed).unwrap().is_none());
    let mut invalid = request("worker");
    invalid.retire_after_tasks = 0;
    assert!(store.claim_next_task(invalid).is_err());
    assert_eq!(
        store
            .claim_next_task(request("worker"))
            .unwrap()
            .unwrap()
            .item
            .id,
        work.id
    );
}

#[test]
fn independent_connections_race_for_different_overlapping_tasks() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("tasks.sqlite");
    let store = setup(&path);
    let first = item(&store, "first", "first", 1, &["src"]);
    let second = item(&store, "second", "second", 1, &["src/a"]);
    let barrier = Arc::new(Barrier::new(2));
    let handles: Vec<_> = ["first", "second"]
        .into_iter()
        .map(|category| {
            let store = SqliteTaskStore::open(&path, Arc::new(SystemClock)).unwrap();
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                let mut claim = request(category);
                claim.primary_categories = vec![category.into()];
                claim.fallback_categories.clear();
                barrier.wait();
                store.claim_next_task(claim).unwrap()
            })
        })
        .collect();
    let claims: Vec<_> = handles
        .into_iter()
        .filter_map(|handle| handle.join().unwrap())
        .collect();
    assert_eq!(claims.len(), 1);
    assert!(claims[0].item.id == first.id || claims[0].item.id == second.id);
    let statuses = [first, second].map(|work| store.get_item(&work.id).unwrap().unwrap().status);
    assert_eq!(
        statuses
            .iter()
            .filter(|&&status| status == KanbanStatus::InProgress)
            .count(),
        1
    );
    assert_eq!(
        statuses
            .iter()
            .filter(|&&status| status == KanbanStatus::Todo)
            .count(),
        1
    );
}

#[test]
fn scheduling_rejects_duplicate_configuration() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let err = store
        .configure_task(
            &work.id,
            TaskScheduling {
                topic: topic(),
                repo_id: "repo".into(),
                category: "primary".into(),
                priority: 1,
                depends_on: vec![],
                conflict_zones: vec!["src".into()],
                approved: true,
                max_attempts: 3,
                max_merge_failures: 2,
            },
        )
        .unwrap_err();
    assert!(
        matches!(err, noko_tasks::TaskError::InvalidInput(ref message) if message == "task already scheduled")
    );
}

#[test]
fn dispatch_and_lease_operations_are_fenced() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    let first = store.claim_next_task(request("one")).unwrap().unwrap();
    store
        .release_claim(&work.id, "one", first.lease.attempt_epoch)
        .unwrap();
    let second = store.claim_next_task(request("two")).unwrap().unwrap();
    assert!(
        store
            .release_claim(&work.id, "one", first.lease.attempt_epoch)
            .is_err()
    );
    assert!(
        store
            .mark_dispatched(&work.id, "one", first.lease.attempt_epoch)
            .is_err()
    );
    assert!(
        store
            .renew_lease(&work.id, "two", second.lease.attempt_epoch, 99)
            .is_err()
    );
    store
        .mark_dispatched(&work.id, "two", second.lease.attempt_epoch)
        .unwrap();
    assert!(
        store
            .mark_dispatched(&work.id, "two", second.lease.attempt_epoch)
            .is_err()
    );
    assert!(
        store
            .release_claim(&work.id, "two", second.lease.attempt_epoch)
            .is_err()
    );
    let impostor = TopicOutbox::<()>::for_test(topic())
        .drain(|_| Ok::<_, ()>(()))
        .unwrap()
        .unwrap();
    assert!(store.expire_leases(&topic(), 100, impostor).is_err());
    let wrong = TopicOutbox::<()>::for_test(TopicId::new("topic:other").unwrap())
        .drain(|_| Ok::<_, ()>(()))
        .unwrap()
        .unwrap();
    assert!(store.expire_leases(&topic(), 100, wrong).is_err());
    assert_eq!(
        store.get_item(&work.id).unwrap().unwrap().status,
        KanbanStatus::InProgress
    );
}

#[test]
fn operator_unblocks_and_cancels_with_revision_and_fencing() {
    let dir = tempfile::tempdir().unwrap();
    let store = setup(&dir.path().canonicalize().unwrap().join("tasks.sqlite"));
    let work = item(&store, "work", "primary", 1, &["src"]);
    for _ in 0..3 {
        let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
        store
            .mark_dispatched(&work.id, "worker", claim.lease.attempt_epoch)
            .unwrap();
        store
            .expire_leases(&topic(), 100, token(&store, 100))
            .unwrap();
    }
    let blocked = store.get_item(&work.id).unwrap().unwrap();
    assert_eq!(blocked.status, KanbanStatus::Blocked);
    let ready = store
        .set_status(&work.id, KanbanStatus::Todo, blocked.revision)
        .unwrap();
    let claim = store.claim_next_task(request("worker")).unwrap().unwrap();
    assert!(
        store
            .set_status(&work.id, KanbanStatus::Cancelled, ready.revision)
            .is_err()
    );
    let current = store.get_item(&work.id).unwrap().unwrap();
    store
        .set_status(&work.id, KanbanStatus::Cancelled, current.revision)
        .unwrap();
    assert!(
        store
            .submit_for_review(
                &work.id,
                "worker",
                claim.lease.attempt_epoch,
                bundle::proof(&work.id, claim.lease.attempt_epoch)
            )
            .is_err()
    );
    assert!(store.claim_next_task(request("other")).unwrap().is_none());
}

#[path = "support/autonomous_tail.rs"]
mod autonomous_tail;

#[path = "support/outbox.rs"]
mod outbox;
