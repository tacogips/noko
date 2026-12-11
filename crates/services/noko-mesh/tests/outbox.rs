use noko_mesh::outbox::{DEFAULT_MAX_ATTEMPTS, EnqueueOutcome, Entry, Outbox, OutboxKey, OutboxOp};
use std::path::Path;

fn queue(path: &Path, max: usize) -> Outbox {
    let db = noko_mesh::db::open(path, &noko_clock::SystemClock).unwrap();
    Outbox::new(db, max).unwrap()
}
fn entry(id: &str) -> Entry {
    Entry {
        key: OutboxKey {
            target_env: "peer".into(),
            task_id: id.into(),
            attempt_id: "1".into(),
            op: OutboxOp::DroneResult,
            request_id: String::new(),
        },
        payload_json: "{}".into(),
        attempts: 0,
        max_attempts: DEFAULT_MAX_ATTEMPTS,
        next_attempt_at: 0,
        created_at: 0,
    }
}
#[test]
fn outbox_rejects_duplicate_key() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        1,
    );
    let e = entry("1");
    assert_eq!(q.enqueue(&e).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(q.enqueue(&e).unwrap(), EnqueueOutcome::Duplicate);
    assert_eq!(q.due("peer", 0, 10).unwrap(), vec![e]);
}
#[test]
fn outbox_full_fails_closed() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        1,
    );
    assert_eq!(q.enqueue(&entry("1")).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(q.enqueue(&entry("2")).unwrap(), EnqueueOutcome::Full);
    let mut other = entry("3");
    other.key.target_env = "other".into();
    assert_eq!(q.enqueue(&other).unwrap(), EnqueueOutcome::Enqueued);
    assert_eq!(q.due("peer", 0, 10).unwrap().len(), 1);
}
#[test]
fn ack_reclaims_capacity() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        1,
    );
    let e = entry("1");
    q.enqueue(&e).unwrap();
    assert!(q.ack(&e.key).unwrap());
    assert!(!q.ack(&e.key).unwrap());
    assert_eq!(q.enqueue(&entry("2")).unwrap(), EnqueueOutcome::Enqueued);
}
#[test]
fn dead_letter_after_max_attempts() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        1,
    );
    let mut e = entry("1");
    e.max_attempts = 2;
    q.enqueue(&e).unwrap();
    q.record_retry(&e.key, 0).unwrap();
    assert!(q.prune_dead_letters().unwrap().is_empty());
    q.record_retry(&e.key, 1000).unwrap();
    let moved = q.prune_dead_letters().unwrap();
    assert_eq!(moved.len(), 1);
    assert_eq!(moved[0].attempts, 2);
    assert_eq!(q.dead_letter_count("peer").unwrap(), 1);
    assert!(q.due("peer", i64::MAX, 10).unwrap().is_empty());
}
#[test]
fn outbox_survives_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir
        .path()
        .canonicalize()
        .unwrap()
        .join("private")
        .join("mesh.sqlite");
    let e = entry("1");
    {
        let mut q = queue(&path, 1);
        q.enqueue(&e).unwrap();
    }
    let q = queue(&path, 1);
    assert_eq!(q.due("peer", 0, 10).unwrap(), vec![e]);
}
#[test]
fn backoff_bounded_at_five_minutes() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        1,
    );
    let e = entry("1");
    q.enqueue(&e).unwrap();
    for n in 0..12 {
        q.record_retry(&e.key, 0).unwrap();
        let item = q.due("peer", i64::MAX, 1).unwrap().remove(0);
        assert_eq!(item.next_attempt_at, (1000_i64 * (1_i64 << n)).min(300_000));
    }
}

#[test]
fn reconnect_makes_only_that_peers_entries_due_without_erasing_attempts() {
    let dir = tempfile::tempdir().unwrap();
    let mut q = queue(
        &dir.path()
            .canonicalize()
            .unwrap()
            .join("private")
            .join("mesh.sqlite"),
        2,
    );
    let first = entry("1");
    let mut other = entry("2");
    other.key.target_env = "other".into();
    q.enqueue(&first).unwrap();
    q.enqueue(&other).unwrap();
    q.record_retry(&first.key, 0).unwrap();
    q.record_retry(&other.key, 0).unwrap();
    q.resume_target("peer", 10).unwrap();
    assert_eq!(q.due("peer", 10, 10).unwrap()[0].attempts, 1);
    assert!(q.due("other", 10, 10).unwrap().is_empty());
}
