use noko_fsafe::Root;
use noko_registry::wfhistory::{
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    inventory::inventory,
    snapshots::{SnapshotError, SnapshotStore},
};
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn history_paging_boundaries_and_validation() {
    let temp = tempfile::tempdir().unwrap();
    let scope = temp.path().canonicalize().unwrap();
    fs::set_permissions(&scope, fs::Permissions::from_mode(0o700)).unwrap();
    let history = scope.join("history");
    let ownership = scope.join("ownership");
    fs::create_dir(&history).unwrap();
    fs::create_dir(&ownership).unwrap();
    fs::write(
        ownership.join("workflow.json"),
        r#"{"id":"demo","nodes":[]}"#,
    )
    .unwrap();
    let path = ownership.to_str().unwrap().to_owned();
    let identity = BundleIdentity {
        workflow_id: "demo".into(),
        source_scope: HistoryScope::Project,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: path.clone(),
        ownership_root: path,
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    };
    let inventory = inventory(
        identity.clone(),
        &Root::open(&ownership, true, None).unwrap(),
    )
    .unwrap();
    let store = SnapshotStore::open(&scope, &history, &ownership).unwrap();
    assert!(matches!(
        store.list_bundles(&identity, 1, Some("missing")),
        Err(SnapshotError::NotFound)
    ));
    let time = chrono::DateTime::parse_from_rfc3339("2025-01-01T00:00:00Z")
        .unwrap()
        .to_utc();
    store.publish_bundle("z", &inventory, time).unwrap();
    store
        .publish_bundle("b", &inventory, time + chrono::Duration::seconds(1))
        .unwrap();
    store
        .publish_bundle("a", &inventory, time + chrono::Duration::seconds(2))
        .unwrap();
    store
        .publish_bundle("c", &inventory, time + chrono::Duration::seconds(2))
        .unwrap();
    let ids = |limit, cursor| {
        store
            .list_bundles(&identity, limit, cursor)
            .unwrap()
            .into_iter()
            .map(|m| m.snapshot_id)
            .collect::<Vec<_>>()
    };
    assert_eq!(ids(1, None), ["c"]);
    assert_eq!(ids(1000, None), ["c", "a", "b", "z"]);
    assert_eq!(ids(2, Some("c")), ["a", "b"]);
    assert_eq!(ids(2, Some("z")), Vec::<String>::new());
    for cursor in ["", "a/b", "a..b", "a\nb"] {
        assert!(matches!(
            store.list_bundles(&identity, 1, Some(cursor)),
            Err(SnapshotError::InvalidPaging)
        ));
    }
    for limit in [0, 1001] {
        assert!(matches!(
            store.list_bundles(&identity, limit, None),
            Err(SnapshotError::InvalidPaging)
        ));
    }
    for cursor in ["missing", "valid.name", "valid\\name"] {
        assert!(matches!(
            store.list_bundles(&identity, 1, Some(cursor)),
            Err(SnapshotError::NotFound)
        ));
    }
}
