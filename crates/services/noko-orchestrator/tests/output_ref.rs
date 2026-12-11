use noko_orchestrator::{
    db,
    ids::{AttemptId, DroneId, OutputRefId},
    output_ref::{AllowedTopics, DEFAULT_MAX_BYTES, OutputStore},
    receipt::{DroneCompletionReceipt, DroneTerminalStatus},
};
use noko_tasks::TopicId;
use tempfile::TempDir;

fn setup() -> (TempDir, OutputStore, DroneId, AttemptId, TopicId) {
    let dir = tempfile::tempdir().unwrap();
    let app_root = dir.path().canonicalize().unwrap().join("private");
    let db = db::open(&app_root.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    let store = OutputStore::open(&app_root, db).unwrap();
    let drone = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    (
        dir,
        store,
        drone,
        1_u64.try_into().unwrap(),
        TopicId::new("topic:one").unwrap(),
    )
}
fn receipt(drone: DroneId, topic: &TopicId) -> DroneCompletionReceipt {
    DroneCompletionReceipt {
        drone_id: drone,
        topic: topic.clone(),
        status: DroneTerminalStatus::Completed,
        exit_code: Some(0),
        steps_completed: 1,
        artifact_count: 0,
        output_ref: OutputRefId::try_from(uuid::Uuid::now_v7()).unwrap(),
    }
}
fn commit(
    store: &mut OutputStore,
    drone: DroneId,
    attempt: AttemptId,
    topic: &TopicId,
    body: &[u8],
) -> OutputRefId {
    store
        .commit(
            drone,
            attempt,
            topic,
            "text/plain",
            body,
            DEFAULT_MAX_BYTES,
            receipt(drone, topic),
        )
        .unwrap()
}
#[test]
fn output_commit_then_receipt() {
    let (_dir, mut store, drone, attempt, topic) = setup();
    let id = commit(&mut store, drone, attempt, &topic, b"hello world");
    assert_eq!(store.read_range(id, 6, 5).unwrap(), b"world");
    assert_eq!(
        store
            .issue_receipt(drone, attempt)
            .unwrap()
            .unwrap()
            .output_ref,
        id
    );
}
#[test]
fn receipt_not_issued_twice() {
    let (_dir, mut store, drone, attempt, topic) = setup();
    commit(&mut store, drone, attempt, &topic, b"body");
    assert!(store.issue_receipt(drone, attempt).unwrap().is_some());
    assert!(store.issue_receipt(drone, attempt).unwrap().is_none());
}
#[test]
fn uncommitted_output_has_no_receipt() {
    let (_dir, mut store, drone, attempt, _) = setup();
    assert!(store.issue_receipt(drone, attempt).unwrap().is_none());
}
#[test]
fn commit_idempotent_per_attempt() {
    let (_dir, mut store, drone, attempt, topic) = setup();
    let first = commit(&mut store, drone, attempt, &topic, b"first");
    let before = std::fs::read_dir(_dir.path().join("private/drones/outputs"))
        .unwrap()
        .count();
    let second = commit(&mut store, drone, attempt, &topic, b"second");
    assert_eq!(
        std::fs::read_dir(_dir.path().join("private/drones/outputs"))
            .unwrap()
            .count(),
        before
    );
    assert_eq!(first, second);
    assert_eq!(store.read_range(first, 0, 100).unwrap(), b"first");
}
#[test]
fn cross_topic_output_denied() {
    let (_dir, mut store, drone, attempt, topic) = setup();
    let id = commit(&mut store, drone, attempt, &topic, b"body");
    let scope = AllowedTopics::Only(vec![TopicId::new("topic:two").unwrap()]);
    assert!(store.resolve_authorized(&scope, id).unwrap().is_none());
    assert!(
        store
            .resolve_authorized(&AllowedTopics::Only(vec![topic]), id)
            .unwrap()
            .is_some()
    );
}
#[test]
fn followups_all_or_nothing() {
    let (_dir, mut store, drone, attempt, topic) = setup();
    let id = commit(&mut store, drone, attempt, &topic, b"body");
    let missing = OutputRefId::try_from(uuid::Uuid::now_v7()).unwrap();
    assert!(
        store
            .authorize_followups(&AllowedTopics::All, &[id, missing])
            .unwrap()
            .is_none()
    );
    assert_eq!(
        store
            .authorize_followups(&AllowedTopics::All, &[id])
            .unwrap()
            .unwrap()
            .len(),
        1
    );
}
#[test]
fn output_size_cap_enforced() {
    let (dir, mut store, drone, attempt, topic) = setup();
    assert!(
        store
            .commit(
                drone,
                attempt,
                &topic,
                "text/plain",
                &b"12345"[..],
                4,
                receipt(drone, &topic)
            )
            .is_err()
    );
    assert!(store.issue_receipt(drone, attempt).unwrap().is_none());
    let output_dir = dir.path().join("private/drones/outputs");
    assert!(std::fs::read_dir(output_dir).unwrap().all(|entry| {
        !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".stage-")
    }));
}
#[cfg(unix)]
#[test]
fn output_rejects_symlinked_root() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let other = tempfile::tempdir().unwrap();
    let app_root = dir.path().canonicalize().unwrap().join("private");
    let db = db::open(&app_root.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    symlink(other.path(), app_root.join("drones")).unwrap();
    assert!(OutputStore::open(&app_root, db).is_err());
}
#[test]
fn launch_digest_changes_on_param_drift() {
    use noko_orchestrator::caps::{Executor, LaunchDigest, LaunchInputs, WorkspaceSnapshot};
    let mut input = LaunchInputs {
        payloads: Default::default(),
        workflow_sha256: "abc".into(),
        params: serde_json::json!({"key": 1}),
        workspace_snapshot: WorkspaceSnapshot::None,
        executor: Executor::Local,
        effective_policy: Default::default(),
    };
    let first = LaunchDigest::compute(&input).unwrap();
    input.params = serde_json::json!({"key": 2});
    assert_ne!(first, LaunchDigest::compute(&input).unwrap());
}

#[test]
fn committed_at_uses_injected_clock() {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().canonicalize().unwrap().join("private");
    let instant = "2024-03-02T01:02:03Z".parse().unwrap();
    let clock = std::sync::Arc::new(noko_clock::FakeClock::new(instant));
    let db = db::open(&app.join("service.sqlite"), clock.as_ref()).unwrap();
    let mut store = OutputStore::open_with_clock(&app, db, clock).unwrap();
    let drone = DroneId::try_from(uuid::Uuid::now_v7()).unwrap();
    let topic = TopicId::new("topic:one").unwrap();
    let id = commit(
        &mut store,
        drone,
        1_u64.try_into().unwrap(),
        &topic,
        b"body",
    );
    assert_eq!(
        store
            .resolve_authorized(&AllowedTopics::All, id)
            .unwrap()
            .unwrap()
            .committed_at,
        "2024-03-02T01:02:03+00:00"
    );
}

#[cfg(unix)]
#[test]
fn output_rejects_symlinked_outputs_directory() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let other = tempfile::tempdir().unwrap();
    let app = dir.path().canonicalize().unwrap().join("private");
    let db = db::open(&app.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    std::fs::create_dir(app.join("drones")).unwrap();
    symlink(other.path(), app.join("drones/outputs")).unwrap();
    assert!(OutputStore::open(&app, db).is_err());
}

#[cfg(unix)]
#[test]
fn output_rejects_symlinked_app_root() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let base = dir.path().canonicalize().unwrap();
    let app = base.join("private");
    let db = db::open(&app.join("service.sqlite"), &noko_clock::SystemClock).unwrap();
    let alias = base.join("alias");
    symlink(&app, &alias).unwrap();
    assert!(OutputStore::open(&alias, db).is_err());
}
