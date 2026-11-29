use noko_distributed::{
    artifact::validate_artifacts,
    model::{JobOutcome, JobRequest, JobResult, NodeRequest, ReturnedArtifact},
    store::SnapshotStore,
};
use noko_workflow::{
    model::{NodeKind, PluginId, SleepNode},
    placement::{Placement, PlacementTarget},
    plugin::AuthorizedPluginTarget,
};
use serde_json::json;

fn request(target: Option<AuthorizedPluginTarget>) -> JobRequest {
    JobRequest::Typed(Box::new(NodeRequest {
        execution_key: "session/execution".into(),
        placement: Placement {
            target: PlacementTarget::default(),
            workspace: "workspace".into(),
            exports: vec!["out".into()],
        },
        node_kind: NodeKind::Sleep(SleepNode::default()),
        plugin_id: None,
        preflight_plugin_target: target,
        version: None,
        integrity_digest: None,
        input: json!({}),
        exports: vec!["out".into()],
    }))
}

#[test]
fn canonical_store_round_trips_all_authorized_targets() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap().join("jobs.json");
    let store = SnapshotStore::open(&path).unwrap();
    for target in [
        None,
        Some(AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new("noko/read").unwrap(),
        }),
        Some(AuthorizedPluginTarget::ManifestAction {
            package_id: "pkg".into(),
            action_name: "read".into(),
            version: "1".into(),
            integrity_digest: "sha256:abc".into(),
        }),
    ] {
        let original = request(target);
        store.save(&original).unwrap();
        let encoded = std::fs::read(&path).unwrap();
        assert_eq!(store.load::<JobRequest>().unwrap(), original);
        store.save(&store.load::<JobRequest>().unwrap()).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), encoded);
    }
}

#[test]
fn artifact_contract_requires_exact_unique_safe_exports_and_digest() {
    let request = request(None);
    let artifact = ReturnedArtifact {
        path: "out".into(),
        bytes: vec![],
        digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855".into(),
    };
    let mut result = JobResult {
        outcome: JobOutcome::Succeeded,
        output: json!({}),
        artifacts: vec![artifact.clone()],
        error: None,
    };
    assert!(validate_artifacts(&request, &result).is_ok());
    result.artifacts.clear();
    assert!(validate_artifacts(&request, &result).is_err());
    result.artifacts = vec![artifact.clone(), artifact.clone()];
    assert!(validate_artifacts(&request, &result).is_err());
    result.artifacts = vec![ReturnedArtifact {
        path: "../out".into(),
        ..artifact.clone()
    }];
    assert!(validate_artifacts(&request, &result).is_err());
    result.artifacts = vec![ReturnedArtifact {
        digest: "bad".into(),
        ..artifact.clone()
    }];
    assert!(validate_artifacts(&request, &result).is_err());
    result.artifacts = vec![artifact];
    result.outcome = JobOutcome::Failed;
    assert!(validate_artifacts(&request, &result).is_err());
}
