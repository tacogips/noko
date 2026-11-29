use chrono::Duration;
use noko_clock::SystemClock;
use noko_distributed::{
    controller::{ControllerError, FileJobController},
    model::{JobOutcome, JobRequest, JobResult, LeaseCredentials, NodeRequest, ReturnedArtifact},
};
use noko_flock::LockRegistry;
use noko_workflow::{
    model::{NodeKind, SleepNode},
    placement::{Placement, PlacementTarget},
};
use serde_json::json;
use std::{path::Path, sync::Arc};

fn artifact(path: &str) -> ReturnedArtifact {
    ReturnedArtifact {
        path: path.into(),
        bytes: vec![],
        digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
    }
}

fn typed_request() -> JobRequest {
    JobRequest::Typed(Box::new(NodeRequest {
        execution_key: "session/a".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: vec!["out".into()],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: None,
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports: vec!["out".into()],
    }))
}

async fn rejects_without_mutation(request: JobRequest, results: Vec<JobResult>) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller.enqueue("session/a", request).await.unwrap();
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
    let artifact_path = path.with_extension("json.artifacts");
    for result in results {
        assert!(matches!(
            controller.complete("session/a", &credentials, result).await,
            Err(ControllerError::InvalidJob)
        ));
        assert_eq!(std::fs::read(&path).unwrap(), before);
        assert!(!Path::new(&artifact_path).exists());
    }
}

fn result(outcome: JobOutcome, artifacts: Vec<ReturnedArtifact>) -> JobResult {
    JobResult {
        outcome,
        output: json!({}),
        artifacts,
        error: None,
    }
}

#[tokio::test]
async fn rejected_export_contracts_leave_no_files_or_snapshot_changes() {
    let valid = artifact("out");
    let mut bad_digest = valid.clone();
    bad_digest.digest = "incorrect".into();
    let mut oversized = valid.clone();
    oversized.bytes = vec![0; 512 * 1024 + 1];
    oversized.digest = "eda6e9fb7e8bed184a10de09683556f9fc1720ffc1af5fa73f4891c7dec70bca".into();
    let too_many = (0..17)
        .map(|index| artifact(&format!("out{index}")))
        .collect();
    rejects_without_mutation(
        typed_request(),
        vec![
            result(JobOutcome::Succeeded, vec![]),
            result(
                JobOutcome::Succeeded,
                vec![valid.clone(), artifact("extra")],
            ),
            result(JobOutcome::Succeeded, vec![valid.clone(), valid.clone()]),
            result(JobOutcome::Succeeded, vec![artifact("../out")]),
            result(JobOutcome::Succeeded, too_many),
            result(JobOutcome::Succeeded, vec![oversized]),
            result(JobOutcome::Succeeded, vec![bad_digest]),
            result(JobOutcome::Failed, vec![valid.clone()]),
        ],
    )
    .await;
    rejects_without_mutation(
        JobRequest::Raw(json!({})),
        vec![result(JobOutcome::Succeeded, vec![valid])],
    )
    .await;
}

#[tokio::test]
async fn unsafe_requested_export_is_rejected_before_materialization() {
    let mut request = typed_request();
    let JobRequest::Typed(node) = &mut request else {
        unreachable!()
    };
    node.exports = vec!["../out".into()];
    let response = result(JobOutcome::Succeeded, vec![artifact("../out")]);
    assert_eq!(
        noko_distributed::artifact::validate_artifacts(&request, &response),
        Err("invalid exports")
    );
    rejects_without_mutation(request, vec![response]).await;
}

#[cfg(unix)]
#[tokio::test]
async fn persisted_snapshot_and_artifacts_have_private_modes() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let controller = FileJobController::open(&path, Arc::new(SystemClock), LockRegistry::new());
    let incarnation = controller.register("worker", 1).await.unwrap();
    controller
        .enqueue("session/a", typed_request())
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
    let returned = artifact("out");
    controller
        .complete(
            "session/a",
            &credentials,
            result(JobOutcome::Succeeded, vec![returned.clone()]),
        )
        .await
        .unwrap();
    let artifact_dir = path.with_extension("json.artifacts");
    assert_eq!(
        std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(
        std::fs::metadata(&artifact_dir)
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(artifact_dir.join(returned.digest))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}
