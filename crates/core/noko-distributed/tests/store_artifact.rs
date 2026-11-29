use noko_distributed::{
    artifact::validate_artifacts,
    model::{JobOutcome, JobRequest, JobResult, ReturnedArtifact},
    store::{SnapshotStore, StoreLock},
};
use noko_flock::LockRegistry;
use serde_json::json;
use tokio_util::sync::CancellationToken;

#[test]
fn snapshot_is_canonical_and_round_trips() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let store = SnapshotStore::open(&path).unwrap();
    let input = json!({"z": {"y": 1, "a": 2}, "a": 3});
    store.save(&input).unwrap();
    assert_eq!(
        std::fs::read_to_string(path).unwrap(),
        r#"{"a":3,"z":{"a":2,"y":1}}"#
    );
    assert_eq!(store.load::<serde_json::Value>().unwrap(), input);
}

#[cfg(unix)]
#[test]
fn snapshot_rejects_symlinked_parent() {
    let dir = tempfile::tempdir().unwrap();
    let parent = dir.path().canonicalize().unwrap();
    let actual = parent.join("actual");
    std::fs::create_dir(&actual).unwrap();
    let link = parent.join("link");
    std::os::unix::fs::symlink(&actual, &link).unwrap();
    assert!(SnapshotStore::open(&link.join("jobs.json")).is_err());
}

#[tokio::test]
async fn lock_can_be_reentered_with_the_holder_token() {
    let dir = tempfile::tempdir().unwrap();
    let lock = StoreLock::new(&dir.path().join("jobs"), LockRegistry::new());
    let guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
    let nested = lock
        .acquire(Some(&guard.token()), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(guard.key(), nested.key());
}

#[test]
fn raw_and_failed_jobs_reject_returned_artifacts() {
    let request = JobRequest::Raw(json!({}));
    for outcome in [JobOutcome::Succeeded, JobOutcome::Failed] {
        let result = JobResult {
            outcome,
            output: json!({}),
            artifacts: vec![ReturnedArtifact {
                path: "out".into(),
                bytes: vec![1],
                digest: "bad".into(),
            }],
            error: None,
        };
        assert!(validate_artifacts(&request, &result).is_err());
    }
}
