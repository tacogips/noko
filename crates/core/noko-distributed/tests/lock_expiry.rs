use std::{future::Future, sync::Arc, task::Poll};

use chrono::{Duration, Utc};
use noko_clock::FakeClock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{
        JobOutcome, JobRequest, JobResult, JobStatus, LeaseCredentials, NodeRequest,
        ReturnedArtifact,
    },
    store::StoreLock,
};
use noko_flock::LockRegistry;
use noko_workflow::{
    model::{NodeKind, SleepNode},
    placement::{Placement, PlacementTarget},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn waiting_operations_cannot_use_pre_lock_time_to_bypass_expiry() {
    for completing in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().canonicalize().unwrap().join("jobs.json");
        let clock = Arc::new(FakeClock::new(Utc::now()));
        let registry = LockRegistry::new();
        let controller = FileJobController::open(&path, clock.clone(), registry.clone());
        let incarnation = controller.register("worker", 1).await.unwrap();
        let request = NodeRequest {
            execution_key: "s/e".into(),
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
            .enqueue("s/e", JobRequest::Typed(Box::new(request)))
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
        let lock = StoreLock::new(&path, registry);
        let guard = lock.acquire(None, CancellationToken::new()).await.unwrap();
        let operation = async {
            if completing {
                controller.complete("s/e", &credentials, JobResult {
                    outcome: JobOutcome::Succeeded,
                    output: json!({}),
                    artifacts: vec![ReturnedArtifact { path: "out".into(), bytes: vec![], digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into() }],
                    error: None,
                }).await
            } else {
                controller
                    .renew("s/e", &credentials, Duration::seconds(60))
                    .await
            }
        };
        tokio::pin!(operation);
        std::future::poll_fn(|cx| match operation.as_mut().poll(cx) {
            Poll::Pending => Poll::Ready(()),
            Poll::Ready(result) => panic!("operation bypassed held lock: {result:?}"),
        })
        .await;
        clock.advance(std::time::Duration::from_secs(2));
        drop(guard);
        assert!(matches!(operation.await, Err(ControllerError::StaleLease)));
        let reopened = FileJobController::open(&path, clock, LockRegistry::new());
        assert_eq!(
            reopened.list_jobs().await.unwrap()[0].status,
            JobStatus::Lost
        );
        assert!(!path.with_extension("json.artifacts").exists());
    }
}
