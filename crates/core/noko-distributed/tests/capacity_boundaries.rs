use noko_distributed::{
    model::{Job, JobRequest, JobStatus},
    store::{MAX_SNAPSHOT_BYTES, SnapshotStore, validate_capacity},
};
use serde_json::json;

#[test]
fn encoded_job_limit_is_inclusive() {
    let mut job = Job {
        id: "session/job".into(),
        status: JobStatus::Queued,
        request: JobRequest::Raw(json!("")),
        lease: None,
        result: None,
        stopped_at: None,
        events: Vec::new(),
        event_count: 0,
        archived: false,
    };
    let overhead = serde_json::to_vec(&job).unwrap().len();
    job.request = JobRequest::Raw(json!("x".repeat(5 * 1024 * 1024 - overhead)));
    assert_eq!(serde_json::to_vec(&job).unwrap().len(), 5 * 1024 * 1024);
    assert!(validate_capacity(&[job.clone()], 0).is_ok());
    job.request = JobRequest::Raw(json!("x".repeat(5 * 1024 * 1024 - overhead + 1)));
    assert!(validate_capacity(&[job], 0).is_err());
}

#[tokio::test]
async fn oversized_sparse_snapshot_is_rejected_without_mutation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let file = std::fs::File::create(&path).unwrap();
    file.set_len(MAX_SNAPSHOT_BYTES as u64).unwrap();
    let store = SnapshotStore::open(&path).unwrap();
    let error = store.load::<serde_json::Value>().unwrap_err();
    assert!(error.downcast_ref::<serde_json::Error>().is_some());
    file.set_len(MAX_SNAPSHOT_BYTES as u64 + 1).unwrap();
    let error = store.load::<serde_json::Value>().unwrap_err();
    assert!(matches!(
        error.downcast_ref::<noko_fsafe::FsafeError>(),
        Some(noko_fsafe::FsafeError::TooLarge)
    ));
    let controller = noko_distributed::controller::FileJobController::open(
        &path,
        std::sync::Arc::new(noko_clock::SystemClock),
        Default::default(),
    );
    assert!(matches!(
        controller
            .enqueue("s/job", JobRequest::Raw(json!(null)))
            .await,
        Err(noko_distributed::controller::ControllerError::StoreCapacityExceeded)
    ));
    assert_eq!(
        file.metadata().unwrap().len(),
        MAX_SNAPSHOT_BYTES as u64 + 1
    );
}

#[test]
fn encoded_result_limit_is_inclusive() {
    use noko_distributed::{
        artifact::validate_artifacts,
        model::{JobOutcome, JobResult},
    };
    let request = JobRequest::Raw(json!(null));
    let mut result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!(""),
        artifacts: vec![],
        error: None,
    };
    let overhead = serde_json::to_vec(&result).unwrap().len();
    result.output = json!("x".repeat(1024 * 1024 - overhead));
    assert_eq!(serde_json::to_vec(&result).unwrap().len(), 1024 * 1024);
    assert!(validate_artifacts(&request, &result).is_ok());
    result.output = json!("x".repeat(1024 * 1024 - overhead + 1));
    assert!(validate_artifacts(&request, &result).is_err());
}

#[tokio::test]
async fn event_batch_and_encoded_size_boundaries_preserve_snapshot() {
    use noko_distributed::{
        controller::{ControllerError, FileJobController},
        model::{JobEvent, LeaseCredentials},
    };
    use std::sync::Arc;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let clock = Arc::new(noko_clock::SystemClock);
    let controller = FileJobController::open(&path, clock, Default::default());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("s/job", JobRequest::Raw(json!(null)))
        .await
        .unwrap();
    let lease = controller
        .claim("worker", &incarnation, chrono::Duration::seconds(60))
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
    let timestamp = chrono::Utc::now();
    let events: Vec<_> = (0..16)
        .map(|seq| JobEvent {
            seq,
            kind: "progress".into(),
            payload: json!(null),
            timestamp,
        })
        .collect();
    controller
        .append_events("s/job", &credentials, &events)
        .await
        .unwrap();
    let before = std::fs::read(&path).unwrap();
    let mut too_many = events.clone();
    too_many.push(events[0].clone());
    assert!(matches!(
        controller
            .append_events("s/job", &credentials, &too_many)
            .await,
        Err(ControllerError::InvalidJob)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
    let mut event = JobEvent {
        seq: 16,
        kind: "progress".into(),
        payload: json!(""),
        timestamp,
    };
    let overhead = serde_json::to_vec(&event).unwrap().len();
    event.payload = json!("x".repeat(16 * 1024 - overhead));
    assert_eq!(serde_json::to_vec(&event).unwrap().len(), 16 * 1024);
    controller
        .append_events("s/job", &credentials, &[event.clone()])
        .await
        .unwrap();
    let before = std::fs::read(&path).unwrap();
    event.seq = 17;
    event.payload = json!("x".repeat(16 * 1024 - overhead + 1));
    assert!(matches!(
        controller
            .append_events("s/job", &credentials, &[event])
            .await,
        Err(ControllerError::InvalidJob)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
}

#[test]
fn artifact_count_limit_is_inclusive() {
    use noko_distributed::{
        artifact::validate_artifacts,
        model::{JobOutcome, JobResult, NodeRequest, ReturnedArtifact},
    };
    use noko_workflow::{
        model::{NodeKind, SleepNode},
        placement::{Placement, PlacementTarget},
    };
    let paths: Vec<_> = (0..17).map(|index| format!("out-{index}")).collect();
    let mut node = NodeRequest {
        execution_key: "s/job".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "work".into(),
            exports: vec![],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!(null),
        exports: paths[..16].to_vec(),
    };
    let artifacts: Vec<_> = paths
        .iter()
        .map(|path| ReturnedArtifact {
            path: path.clone(),
            bytes: vec![],
            digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
        })
        .collect();
    let mut result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!(null),
        artifacts: artifacts[..16].to_vec(),
        error: None,
    };
    assert!(validate_artifacts(&JobRequest::Typed(Box::new(node.clone())), &result).is_ok());
    node.exports = paths;
    result.artifacts = artifacts;
    assert!(validate_artifacts(&JobRequest::Typed(Box::new(node)), &result).is_err());
}
