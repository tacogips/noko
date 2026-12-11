use chrono::Duration;
use noko_clock::SystemClock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{JobOutcome, JobRequest, JobResult, JobStatus, LeaseCredentials},
    store::MAX_LEASED_JOBS,
};
use noko_flock::LockRegistry;
use serde_json::json;
use std::sync::Arc;

#[tokio::test]
async fn projected_claim_skips_rejected_jobs_and_old_claim_remains_unfiltered() {
    let dir = tempfile::tempdir().unwrap();
    let controller = FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs"),
        Arc::new(SystemClock),
        LockRegistry::new(),
    );
    let incarnation = controller.register("worker", 2).await.unwrap();
    controller
        .enqueue("a-rejected", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    controller
        .enqueue("b-accepted", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let (claimed, projected_token) = controller
        .claim_projected("worker", &incarnation, Duration::seconds(60), |job| {
            (job.id == "b-accepted").then(|| job.lease.as_ref().unwrap().token.clone())
        })
        .await
        .unwrap()
        .unwrap();
    assert_eq!(claimed.id, "b-accepted");
    assert_eq!(claimed.lease.unwrap().token, projected_token);
    let jobs = controller.list_jobs().await.unwrap();
    assert_eq!(jobs[0].status, JobStatus::Queued);
    assert!(jobs[0].lease.is_none());
    assert_eq!(
        controller
            .claim("worker", &incarnation, Duration::seconds(60))
            .await
            .unwrap()
            .unwrap()
            .id,
        "a-rejected"
    );
}

#[tokio::test]
async fn durable_claim_complete_replay_and_cancel_acknowledgement() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/a", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let job = controller
        .claim("worker", &incarnation, Duration::seconds(60))
        .await
        .unwrap()
        .unwrap();
    let lease = job.lease.unwrap();
    let credentials = LeaseCredentials {
        worker_id: lease.worker_id,
        incarnation: lease.incarnation,
        token: lease.token,
    };
    let result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({"ok":true}),
        artifacts: vec![],
        error: None,
    };
    controller
        .complete("session/a", &credentials, result.clone())
        .await
        .unwrap();
    let reopened = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    reopened
        .complete("session/a", &credentials, result.clone())
        .await
        .unwrap();
    let mut changed = result;
    changed.output = json!(false);
    assert!(matches!(
        reopened.complete("session/a", &credentials, changed).await,
        Err(ControllerError::ConflictingResult)
    ));
    reopened
        .enqueue("session/b", JobRequest::Raw(json!({})))
        .await
        .unwrap();
    let lease = reopened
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
    reopened.cancel("session/b").await.unwrap();
    reopened
        .acknowledge_stopped("session/b", &credentials)
        .await
        .unwrap();
    let jobs = reopened.list_jobs().await.unwrap();
    assert!(jobs.iter().any(|job| job.id == "session/b"
        && job.status == JobStatus::Cancelled
        && job.stopped_at.is_some()));
}

#[tokio::test]
async fn archived_completion_can_be_replayed() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    let result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!(null),
        artifacts: vec![],
        error: None,
    };
    let mut first = None;
    for index in 0..17 {
        let id = format!("session/{index:02}");
        controller
            .enqueue(&id, JobRequest::Raw(json!({})))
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
        controller
            .complete(&id, &credentials, result.clone())
            .await
            .unwrap();
        if first.is_none() {
            first = Some((id, credentials));
        }
    }
    let state: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(state["jobs"].as_object().unwrap().len(), 16);
    assert_eq!(state["archives"].as_object().unwrap().len(), 1);
    let (id, credentials) = first.unwrap();
    controller
        .complete(&id, &credentials, result)
        .await
        .unwrap();
}

#[tokio::test]
async fn events_replay_after_retention_boundary() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/a", JobRequest::Raw(json!(null)))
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
    let events: Vec<_> = (0..129)
        .map(|seq| noko_distributed::model::JobEvent {
            seq,
            kind: "progress".into(),
            payload: json!(seq),
            timestamp: chrono::Utc::now(),
        })
        .collect();
    for batch in events.chunks(16) {
        controller
            .append_events("session/a", &credentials, batch)
            .await
            .unwrap();
    }
    controller
        .append_events("session/a", &credentials, &events[..1])
        .await
        .unwrap();
    let mut changed = events[0].clone();
    changed.payload = json!("different");
    assert!(matches!(
        controller
            .append_events("session/a", &credentials, &[changed])
            .await,
        Err(ControllerError::ConflictingJob)
    ));
    let job = controller.list_jobs().await.unwrap().remove(0);
    assert_eq!(job.events.len(), 128);
    assert_eq!(job.event_count, 129);
}

#[tokio::test]
async fn claim_enforces_both_worker_and_group_placement() {
    use noko_distributed::model::NodeRequest;
    use noko_workflow::{
        model::{NodeKind, SleepNode},
        placement::{Placement, PlacementTarget},
    };
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(path, Arc::new(SystemClock), LockRegistry::new());
    let wrong_worker = controller
        .register_with_groups("other", 1, vec!["gpu".into()])
        .await
        .unwrap();
    let missing_group = controller.register("target", 1).await.unwrap();
    let request = NodeRequest {
        execution_key: "session/a".into(),
        placement: Placement {
            target: PlacementTarget {
                worker_id: Some("target".into()),
                group: Some("gpu".into()),
            },
            workspace: "workspace".into(),
            exports: vec![],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports: vec![],
    };
    controller
        .enqueue("session/a", JobRequest::Typed(Box::new(request)))
        .await
        .unwrap();
    assert!(
        controller
            .claim("other", &wrong_worker, Duration::seconds(30))
            .await
            .unwrap()
            .is_none()
    );
    assert!(
        controller
            .claim("target", &missing_group, Duration::seconds(30))
            .await
            .unwrap()
            .is_none()
    );
    let matched = controller
        .register_with_groups("target", 1, vec!["gpu".into()])
        .await
        .unwrap();
    assert_eq!(
        controller
            .claim("target", &matched, Duration::seconds(30))
            .await
            .unwrap()
            .unwrap()
            .id,
        "session/a"
    );
}

#[tokio::test]
async fn stale_renewal_persists_expired_lease_as_lost() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let clock = Arc::new(noko_clock::FakeClock::new(chrono::Utc::now()));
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
    clock.advance(std::time::Duration::from_secs(1));
    assert!(matches!(
        controller
            .renew("session/a", &credentials, Duration::seconds(5))
            .await,
        Err(ControllerError::StaleLease)
    ));
    let persisted: serde_json::Value =
        serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert_eq!(persisted["jobs"]["session/a"]["status"], "lost");
}

#[tokio::test]
async fn claim_returns_none_while_the_store_lease_cap_is_full() {
    let dir = tempfile::tempdir().unwrap();
    let controller = FileJobController::open(
        dir.path().canonicalize().unwrap().join("jobs.json"),
        Arc::new(SystemClock),
        LockRegistry::new(),
    );
    let capacity = u32::try_from(MAX_LEASED_JOBS).unwrap() + 8;
    let incarnation = controller.register("worker", capacity).await.unwrap();
    for index in 0..=MAX_LEASED_JOBS {
        controller
            .enqueue(&format!("session/{index:02}"), JobRequest::Raw(json!({})))
            .await
            .unwrap();
    }
    let claim = || controller.claim("worker", &incarnation, Duration::minutes(10));
    let mut claimed = Vec::new();
    for _ in 0..MAX_LEASED_JOBS {
        claimed.push(claim().await.unwrap().unwrap());
    }
    assert!(claim().await.unwrap().is_none());
    let queued: Vec<_> = controller
        .list_jobs()
        .await
        .unwrap()
        .into_iter()
        .filter(|job| job.status == JobStatus::Queued)
        .collect();
    assert_eq!(queued.len(), 1);

    let finished = claimed.pop().unwrap();
    let lease = finished.lease.unwrap();
    controller
        .complete(
            &finished.id,
            &LeaseCredentials {
                worker_id: lease.worker_id,
                incarnation: lease.incarnation,
                token: lease.token,
            },
            JobResult {
                outcome: JobOutcome::Succeeded,
                output: json!(null),
                artifacts: vec![],
                error: None,
            },
        )
        .await
        .unwrap();
    assert_eq!(claim().await.unwrap().unwrap().id, queued[0].id);
}
