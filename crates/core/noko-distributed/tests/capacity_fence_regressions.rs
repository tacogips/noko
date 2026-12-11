use chrono::Duration;
use noko_clock::FakeClock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{Job, JobRequest, JobStatus, LeaseCredentials},
    store::{archive_eligible, validate_capacity},
};
use noko_flock::LockRegistry;
use serde_json::json;
use std::sync::Arc;

fn job(status: JobStatus) -> Job {
    Job {
        id: "session/job".into(),
        status,
        request: JobRequest::Raw(json!(null)),
        lease: None,
        result: None,
        stopped_at: None,
        events: vec![],
        event_count: 0,
        archived: false,
    }
}

#[test]
fn archive_fence_accepts_nonterminal_jobs() {
    assert!(archive_eligible(&job(JobStatus::Queued)));
    assert!(archive_eligible(&job(JobStatus::Leased)));
}

#[test]
fn capacity_limits_accept_boundary_and_reject_overflow() {
    let queued = job(JobStatus::Queued);
    assert!(validate_capacity(&vec![queued.clone(); 10_000], 1_024).is_ok());
    assert!(validate_capacity(&vec![queued.clone(); 10_001], 1_024).is_err());
    assert!(validate_capacity(&[], 1_025).is_err());
    let leased = job(JobStatus::Leased);
    assert!(validate_capacity(&vec![leased.clone(); 32], 1).is_ok());
    assert!(validate_capacity(&vec![leased; 33], 1).is_err());
    let mut large = queued;
    large.request = JobRequest::Raw(json!("x".repeat(5 * 1024 * 1024)));
    assert!(validate_capacity(&[large], 1).is_err());
}

#[tokio::test]
async fn registration_capacity_and_reincarnation_are_persistently_fenced() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let controller = FileJobController::open(&path, clock.clone(), LockRegistry::new());
    assert!(matches!(
        controller.register("worker", 0).await,
        Err(ControllerError::InvalidJob)
    ));
    assert!(matches!(
        controller.register("worker", 1025).await,
        Err(ControllerError::InvalidJob)
    ));
    let incarnation = controller.register("worker", 1).await.unwrap();
    for id in ["session/a", "session/b"] {
        controller
            .enqueue(id, JobRequest::Raw(json!(null)))
            .await
            .unwrap();
    }
    let lease = controller
        .claim("worker", &incarnation, Duration::seconds(5))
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
    assert!(
        controller
            .claim("worker", &incarnation, Duration::seconds(5))
            .await
            .unwrap()
            .is_none()
    );
    let next = controller.register("worker", 1024).await.unwrap();
    assert_ne!(next, incarnation);
    let reopened = FileJobController::open(&path, clock, LockRegistry::new());
    assert!(matches!(
        reopened
            .renew("session/a", &credentials, Duration::seconds(5))
            .await,
        Err(ControllerError::StaleWorker)
    ));
    let jobs = reopened.list_jobs().await.unwrap();
    assert_eq!(
        jobs.iter()
            .find(|job| job.id == "session/a")
            .unwrap()
            .status,
        JobStatus::Lost
    );
    reopened.cancel("session/a").await.unwrap();
    assert_eq!(
        reopened
            .list_jobs()
            .await
            .unwrap()
            .iter()
            .find(|job| job.id == "session/a")
            .unwrap()
            .status,
        JobStatus::Lost
    );
}

#[tokio::test]
async fn cancelled_claim_is_not_archivable_until_acknowledged_after_expiry() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let clock = Arc::new(FakeClock::new(chrono::Utc::now()));
    let controller = FileJobController::open(&path, clock.clone(), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/a", JobRequest::Raw(json!(null)))
        .await
        .unwrap();
    let lease = controller
        .claim("worker", &incarnation, Duration::seconds(1))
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
    controller.cancel("session/a").await.unwrap();
    assert!(!archive_eligible(&controller.list_jobs().await.unwrap()[0]));
    clock.advance(std::time::Duration::from_secs(2));
    let reopened = FileJobController::open(&path, clock, LockRegistry::new());
    let mut stale = credentials.clone();
    stale.token = "incorrect".into();
    assert!(matches!(
        reopened.acknowledge_stopped("session/a", &stale).await,
        Err(ControllerError::StaleLease)
    ));
    reopened
        .acknowledge_stopped("session/a", &credentials)
        .await
        .unwrap();
    reopened
        .acknowledge_stopped("session/a", &credentials)
        .await
        .unwrap();
    let result = reopened.list_jobs().await.unwrap();
    assert!(result[0].stopped_at.is_some());
    assert!(archive_eligible(&result[0]));
}

#[tokio::test]
async fn unacknowledged_cancelled_claim_stays_inline_across_archival() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(
        &path,
        Arc::new(FakeClock::new(chrono::Utc::now())),
        LockRegistry::new(),
    );
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/claimed", JobRequest::Raw(json!(null)))
        .await
        .unwrap();
    let lease = controller
        .claim("worker", &incarnation, Duration::seconds(60))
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
    controller.cancel("session/claimed").await.unwrap();
    for index in 0..17 {
        let id = format!("session/terminal-{index:02}");
        controller
            .enqueue(&id, JobRequest::Raw(json!(null)))
            .await
            .unwrap();
        controller.cancel(&id).await.unwrap();
    }
    let snapshot: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert!(snapshot["jobs"].get("session/claimed").is_some());
    assert!(snapshot["archives"].get("session/claimed").is_none());
    assert_eq!(snapshot["archives"].as_object().unwrap().len(), 1);
    controller
        .acknowledge_stopped("session/claimed", &credentials)
        .await
        .unwrap();
    let snapshot: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert!(snapshot["archives"].get("session/claimed").is_some());
}

#[tokio::test]
async fn encoded_request_payload_limit_preserves_snapshot_on_rejection() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(
        &path,
        Arc::new(FakeClock::new(chrono::Utc::now())),
        LockRegistry::new(),
    );
    let empty = JobRequest::Raw(json!(""));
    let overhead = serde_json::to_vec(&empty).unwrap().len();
    let at_limit = JobRequest::Raw(json!("x".repeat(1024 * 1024 - overhead)));
    assert_eq!(serde_json::to_vec(&at_limit).unwrap().len(), 1024 * 1024);
    controller
        .enqueue("session/accepted", at_limit)
        .await
        .unwrap();
    let before = std::fs::read(&path).unwrap();
    let over_limit = JobRequest::Raw(json!("x".repeat(1024 * 1024 - overhead + 1)));
    assert!(matches!(
        controller.enqueue("session/rejected", over_limit).await,
        Err(ControllerError::InvalidJob)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
}
