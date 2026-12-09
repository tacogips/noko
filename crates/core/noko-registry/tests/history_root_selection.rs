use noko_registry::wfhistory::{
    identity::{BundleIdentity, HistoryScope, HistorySourceKind},
    root::open_history_root,
};
use std::{fs, path::Path};

fn target(scope: HistoryScope, ownership: &Path) -> BundleIdentity {
    BundleIdentity {
        workflow_id: "workflow-1".into(),
        source_scope: scope,
        source_kind: HistorySourceKind::AuthoredWorkflow,
        workflow_directory: ownership.to_str().unwrap().into(),
        ownership_root: ownership.to_str().unwrap().into(),
        package_directory: None,
        package_name: None,
        package_version: None,
        workflow_contract_version: None,
        source_mutable: true,
    }
}

#[test]
fn history_root_selection_scopes_defaults_and_precedence() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let home = root.join("home");
    let work = root.join("work");
    let ownership = root.join("owner");
    fs::create_dir(&home).unwrap();
    fs::create_dir(&work).unwrap();
    fs::create_dir(&ownership).unwrap();
    fs::create_dir_all(home.join(".riela/workflow-history/workflow-1")).unwrap();
    let user = target(HistoryScope::User, &ownership);
    assert!(open_history_root(&user, &work, &home, None, None).is_err());
    fs::create_dir_all(home.join(".noko/workflow-history/workflow-1")).unwrap();
    assert!(open_history_root(&user, &work, &home, None, None).is_ok());
    fs::create_dir_all(work.join("custom/workflow-1")).unwrap();
    fs::create_dir_all(work.join("recorded/workflow-1")).unwrap();
    let project = target(HistoryScope::Project, &ownership);
    assert!(open_history_root(&project, &work, &home, Some("recorded"), Some("missing")).is_ok());
    assert!(open_history_root(&project, &work, &home, None, Some("custom")).is_ok());
    assert!(open_history_root(&project, &work, &home, Some("missing"), Some("custom")).is_err());
}

#[test]
fn history_root_selection_rejects_unsafe_paths_and_ids() {
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let scope = tmp.path().canonicalize().unwrap();
    let owner = scope.join("owner");
    fs::create_dir(&owner).unwrap();
    fs::create_dir_all(scope.join("history/workflow-1")).unwrap();
    symlink(scope.join("history"), scope.join("link")).unwrap();
    let mut identity = target(HistoryScope::Direct, &owner);
    assert!(open_history_root(&identity, &scope, &scope, None, Some("../history")).is_err());
    assert!(open_history_root(&identity, &scope, &scope, None, Some("link")).is_err());
    identity.workflow_id = "_bad".into();
    assert!(open_history_root(&identity, &scope, &scope, None, Some("history")).is_err());
    identity.workflow_id = "workflow-1".into();
    identity.ownership_root = scope.join("history").to_str().unwrap().into();
    assert!(open_history_root(&identity, &scope, &scope, None, Some("history")).is_err());
}
