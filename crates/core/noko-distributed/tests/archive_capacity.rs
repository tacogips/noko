use noko_clock::SystemClock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::JobRequest,
};
use noko_flock::LockRegistry;
use serde_json::json;
use std::{fs, sync::Arc};

#[tokio::test]
async fn orphaned_archive_bytes_count_against_capacity_without_snapshot_mutation() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let snapshot = root.join("jobs");
    let history = root.join("jobs.history");
    fs::create_dir(&history).unwrap();
    let orphan = fs::File::create(history.join("orphan")).unwrap();
    orphan.set_len(1024 * 1024 * 1024).unwrap();
    let controller = FileJobController::open(&snapshot, Arc::new(SystemClock), LockRegistry::new());
    controller
        .enqueue("s/first", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let before = fs::read(&snapshot).unwrap();
    orphan.set_len(1024 * 1024 * 1024 + 1).unwrap();
    assert!(matches!(
        controller
            .enqueue("s/second", JobRequest::Raw(json!({})))
            .await,
        Err(ControllerError::StoreCapacityExceeded)
    ));
    assert_eq!(fs::read(&snapshot).unwrap(), before);
}

#[cfg(unix)]
#[tokio::test]
async fn history_rejects_symlink_entries() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let history = root.join("jobs.history");
    fs::create_dir(&history).unwrap();
    std::os::unix::fs::symlink(root.join("missing"), history.join("link")).unwrap();
    let controller = FileJobController::open(
        root.join("jobs"),
        Arc::new(SystemClock),
        LockRegistry::new(),
    );
    assert!(
        controller
            .enqueue("s/job", JobRequest::Raw(json!({})))
            .await
            .is_err()
    );
    assert!(!root.join("jobs").exists());
}

#[tokio::test]
async fn completion_checks_archive_capacity_before_materializing_artifacts() {
    use chrono::Duration;
    use noko_distributed::model::{
        JobOutcome, JobResult, LeaseCredentials, NodeRequest, ReturnedArtifact,
    };
    use noko_workflow::{
        model::{NodeKind, SleepNode},
        placement::{Placement, PlacementTarget},
    };
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let snapshot = root.join("jobs");
    let controller = FileJobController::open(&snapshot, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    let request = NodeRequest {
        execution_key: "s/job".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "work".into(),
            exports: vec!["out".into()],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports: vec!["out".into()],
    };
    controller
        .enqueue("s/job", JobRequest::Typed(Box::new(request)))
        .await
        .unwrap();
    let lease = controller
        .claim("worker", &incarnation, Duration::seconds(30))
        .await
        .unwrap()
        .unwrap()
        .lease
        .unwrap();
    let credentials = LeaseCredentials {
        worker_id: lease.worker_id,
        incarnation: lease.incarnation,
        token: lease.token,
    };
    let before = fs::read(&snapshot).unwrap();
    let history = root.join("jobs.history");
    fs::create_dir(&history).unwrap();
    fs::File::create(history.join("orphan"))
        .unwrap()
        .set_len(1024 * 1024 * 1024 + 1)
        .unwrap();
    let result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({}),
        artifacts: vec![ReturnedArtifact {
            path: "out".into(),
            bytes: vec![],
            digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
        }],
        error: None,
    };
    assert!(matches!(
        controller.complete("s/job", &credentials, result).await,
        Err(ControllerError::StoreCapacityExceeded)
    ));
    assert_eq!(fs::read(snapshot).unwrap(), before);
    assert!(!root.join("jobs.artifacts").exists());
}
