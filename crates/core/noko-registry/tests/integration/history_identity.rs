use noko_registry::wfhistory::identity::{BundleIdentity, HistoryScope, HistorySourceKind};

fn identity() -> BundleIdentity {
    BundleIdentity {
        workflow_id: "workflow-1".into(),
        source_scope: HistoryScope::Project,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: "/workspace/workflow".into(),
        ownership_root: "/workspace/workflow".into(),
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: Some("1".into()),
        source_mutable: true,
    }
}

#[test]
fn authored_history_owner_ignores_only_contract_revision() {
    let original = identity();
    let mut changed = original.clone();
    changed.workflow_contract_version = Some("2".into());
    assert!(original.shares_history_owner(&changed));
    assert!(changed.shares_history_owner(&original));
    changed.ownership_root = "/other".into();
    assert!(!original.shares_history_owner(&changed));
}

#[test]
fn package_history_owner_requires_exact_identity() {
    let mut original = identity();
    original.source_kind = HistorySourceKind::InstalledPackage;
    original.package_name = Some("pkg".into());
    original.package_version = Some("1".into());
    let mut changed = original.clone();
    changed.workflow_contract_version = Some("2".into());
    assert!(!original.shares_history_owner(&changed));
    changed = original.clone();
    changed.package_version = Some("2".into());
    assert!(!original.shares_history_owner(&changed));
    assert!(!original.shares_history_owner(&identity()));
}

#[test]
fn identity_serialization_uses_reference_field_names_and_values() {
    let value = serde_json::to_value(identity()).unwrap();
    assert_eq!(value["sourceKind"], "authored-workflow");
    assert_eq!(value["sourceScope"], "project");
    assert_eq!(value["workflowId"], "workflow-1");
    assert!(value.get("packageName").is_none());
    assert_eq!(
        serde_json::from_value::<BundleIdentity>(value).unwrap(),
        identity()
    );
}
