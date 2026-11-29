use std::sync::Arc;

use chrono::Duration;
use noko_clock::SystemClock;
use noko_distributed::{
    artifact::validate_artifacts,
    controller::{ControllerError, FileJobController},
    model::{JobOutcome, JobRequest, JobResult, LeaseCredentials, NodeRequest, ReturnedArtifact},
};
use noko_flock::LockRegistry;
use noko_workflow::{
    model::{NodeKind, SleepNode},
    placement::{Placement, PlacementTarget},
};
use ring::digest::{SHA256, digest};
use serde_json::json;

#[tokio::test]
async fn aggregate_limit_rejects_before_materialization() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let exports = vec!["first".to_string(), "second".to_string()];
    let request = JobRequest::Typed(Box::new(NodeRequest {
        execution_key: "session/a".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: exports.clone(),
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports,
    }));
    let make_artifact = |name: &str, length, byte| {
        let bytes = vec![byte; length];
        let digest = digest(&SHA256, &bytes)
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        ReturnedArtifact {
            path: name.into(),
            bytes,
            digest,
        }
    };
    let result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({}),
        artifacts: vec![
            make_artifact("first", 256 * 1024, 0xa5),
            make_artifact("second", 256 * 1024 + 1, 0x5a),
        ],
        error: None,
    };
    assert!(serde_json::to_vec(&result).unwrap().len() < 1024 * 1024);
    assert_eq!(
        validate_artifacts(&request, &result),
        Err("artifact capacity exceeded")
    );
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/a", request.clone())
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
    let before = std::fs::read(&path).unwrap();
    assert!(matches!(
        controller.complete("session/a", &credentials, result).await,
        Err(ControllerError::InvalidJob)
    ));
    assert_eq!(std::fs::read(&path).unwrap(), before);
    let artifact_dir = path.with_extension("json.artifacts");
    assert!(!artifact_dir.exists());
    let exact = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({}),
        artifacts: vec![
            make_artifact("first", 256 * 1024, 0xa5),
            make_artifact("second", 256 * 1024, 0x5a),
        ],
        error: None,
    };
    assert!(serde_json::to_vec(&exact).unwrap().len() < 1024 * 1024);
    assert!(validate_artifacts(&request, &exact).is_ok());
    controller
        .complete("session/a", &credentials, exact.clone())
        .await
        .unwrap();
    for artifact in &exact.artifacts {
        assert_eq!(
            std::fs::read(artifact_dir.join(&artifact.digest)).unwrap(),
            artifact.bytes
        );
    }
    let reopened = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let saved = reopened.list_jobs().await.unwrap();
    assert_eq!(saved[0].result.as_ref(), Some(&exact));
}
