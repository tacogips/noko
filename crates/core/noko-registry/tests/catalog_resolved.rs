#![cfg(unix)]
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_workflow::model::WorkflowDefinition;
use std::{fs, os::unix::fs::PermissionsExt};

fn query(name: &str) -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: name.into(),
        origin_id: None,
        include_deactivated: false,
    }
}

#[test]
fn catalog_shared_node_resolves_from_its_own_origin() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let workflows = home.join("workflows");
    for name in ["child", "base"] {
        fs::create_dir_all(workflows.join(name)).unwrap();
    }
    fs::write(workflows.join("child/workflow.json"), r#"{"id":"child","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"base","nodeId":"bb"}}]}"#).unwrap();
    fs::write(
        workflows.join("base/workflow.json"),
        r#"{"id":"base","nodeRegistry":[{"id":"bb","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(
        workflows.join("base/node.json"),
        r#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#,
    )
    .unwrap();
    fs::write(workflows.join("base/prompt.txt"), "base prompt").unwrap();
    let registry = MutableRegistry::new(home.join("temporary-workflows"), home.clone());
    let catalog = Catalog::new(home.join("project"), home.clone(), registry);
    let (_, bundle) = catalog.load_resolved(&query("child")).unwrap();
    assert_eq!(
        bundle.node_payloads.values().next().unwrap()["promptTemplate"],
        "base prompt"
    );
}

#[test]
fn catalog_mutable_snapshot_lives_with_the_dispatch_graph() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let registry_dir = home.join("temporary-workflows");
    fs::create_dir_all(registry_dir.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(registry_dir.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        registry_dir.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(registry_dir.join("sample")).unwrap();
    fs::write(registry_dir.join("sample/workflow.json"), r#"{"id":"sample","nodes":[{"id":"run","kind":"command","command":{"executable":"run.sh"}}]}"#).unwrap();
    fs::write(registry_dir.join("sample/run.sh"), "#!/bin/sh\nexit 0").unwrap();
    fs::set_permissions(
        registry_dir.join("sample/run.sh"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    let registry = MutableRegistry::new(registry_dir, home.clone());
    let catalog = Catalog::new(home.join("project"), home.clone(), registry);
    let (_, bundle) = catalog.load_resolved(&query("sample")).unwrap();
    let snapshot = fs::read_dir(&home)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| {
            p.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("noko-temporary-snapshot-")
        })
        .unwrap();
    let definition = WorkflowDefinition::materialize(bundle.workflow)
        .unwrap()
        .with_execution_lease(bundle.pinned_execution.unwrap());
    let dispatch_graph = definition.clone();
    drop(definition);
    assert!(snapshot.exists());
    drop(dispatch_graph);
    assert!(!snapshot.exists());
}

#[test]
fn mixed_catalog_origins_use_a_retained_snapshot_for_inheritance_and_references() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let mutable = home.join("temporary-workflows");
    fs::create_dir_all(mutable.join(".registry-state/locks")).unwrap();
    fs::create_dir_all(mutable.join(".registry-state/transactions")).unwrap();
    fs::set_permissions(
        mutable.join(".registry-state"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    for (path, definition) in [
        (
            home.join("workflows/authored-child"),
            r#"{"id":"authored-child","extends":"mutable-base","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"mutable-base","nodeId":"bb"}}]}"#,
        ),
        (
            mutable.join("mutable-base"),
            r#"{"id":"mutable-base","nodeRegistry":[{"id":"bb","nodeFile":"node.json"}]}"#,
        ),
        (
            mutable.join("mutable-child"),
            r#"{"id":"mutable-child","extends":"authored-base","nodeRegistry":[{"id":"cc","nodeRef":{"workflowId":"authored-base","nodeId":"dd"}}]}"#,
        ),
        (
            home.join("workflows/authored-base"),
            r#"{"id":"authored-base","nodeRegistry":[{"id":"dd","nodeFile":"node.json"}]}"#,
        ),
    ] {
        fs::create_dir_all(&path).unwrap();
        fs::write(path.join("workflow.json"), definition).unwrap();
    }
    for path in [
        mutable.join("mutable-base"),
        home.join("workflows/authored-base"),
    ] {
        fs::write(
            path.join("node.json"),
            r#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#,
        )
        .unwrap();
        fs::write(path.join("prompt.txt"), "origin prompt").unwrap();
    }
    let catalog = Catalog::new(
        home.join("project"),
        home.clone(),
        MutableRegistry::new(mutable, home.clone()),
    );
    for name in ["authored-child", "mutable-child"] {
        let (_, bundle) = catalog.load_resolved(&query(name)).unwrap();
        assert!(bundle.pinned_execution.is_some());
        assert!(
            bundle
                .node_payloads
                .values()
                .any(|node| node["promptTemplate"] == "origin prompt")
        );
    }
    let base = catalog.resolve(&query("mutable-base")).unwrap();
    fs::create_dir(home.join("workflow-state")).unwrap();
    let store = noko_registry::activation::ActivationStore::new(home.join("workflow-state"));
    let locks = noko_flock::LockRegistry::new();
    let mut held = noko_registry::reglock::Held::new();
    held.acquire_activation(&locks, &store.lock_path()).unwrap();
    store
        .set(
            &held,
            noko_registry::activation::OriginId(base.candidate.origin_id),
            Some(noko_registry::activation::ActivationRecord {
                reason: "disabled".into(),
            }),
        )
        .unwrap();
    drop(held);
    assert!(catalog.load_resolved(&query("authored-child")).is_err());
}

#[test]
fn verified_package_parent_assets_are_retained_and_drift_is_rejected() {
    use noko_fsafe::Root;
    use noko_registry::{
        IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
        catalog::{CatalogError, CatalogPackage, CatalogScope, PackageReader, ResolveError},
        compact::closure_revision,
    };
    use std::{path::PathBuf, sync::Arc};

    struct Reader {
        revision: String,
    }
    impl PackageReader for Reader {
        fn read_verified(&self, _: &CatalogPackage, _: &str) -> Result<Vec<u8>, CatalogError> {
            Err(CatalogError::InvalidSource)
        }
        fn with_verified_installation(
            &self,
            package: &CatalogPackage,
            _: &str,
            visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
        ) -> Result<(), CatalogError> {
            let verify = || {
                if closure_revision(&package.root).ok().as_ref() == Some(&self.revision) {
                    Ok(())
                } else {
                    Err(CatalogError::Resolve(ResolveError::DigestMismatch))
                }
            };
            verify()?;
            visit(&Root::open(&package.root, true, None)?)?;
            verify()
        }
    }
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let package = home.join("installed");
    let base = package.join("base");
    let child = home.join("workflows/child");
    fs::create_dir_all(&base).unwrap();
    fs::create_dir_all(&child).unwrap();
    fs::write(
        child.join("workflow.json"),
        r#"{"id":"child","extends":"base"}"#,
    )
    .unwrap();
    fs::write(base.join("workflow.json"), r#"{"id":"base","nodes":[{"id":"run","kind":"command","command":{"executable":"run.sh"}}],"nodeRegistry":[{"id":"aa","nodeFile":"node.json"}]}"#).unwrap();
    fs::write(
        base.join("node.json"),
        r#"{"nodeType":"agent","promptTemplateFile":"prompt.txt"}"#,
    )
    .unwrap();
    fs::write(base.join("prompt.txt"), "verified prompt").unwrap();
    fs::write(base.join("run.sh"), "verified executable").unwrap();
    fs::set_permissions(base.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
    let revision = closure_revision(&package).unwrap();
    let make_catalog = |integrity| {
        Catalog::new(
            home.join("project"),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), home.clone()),
        )
        .with_packages(vec![CatalogPackage {
            scope: CatalogScope::User,
            root: package.clone(),
            manifest: PackageManifestView {
                name: "fixture".into(),
                version: "1".into(),
                kind: PackageKind::Workflow,
                workflows: vec![WorkflowEntry {
                    id: "base".into(),
                    path: PathBuf::from("base"),
                }],
                integrity,
                plugin_actions: vec![],
            },
        }])
        .with_package_reader(Arc::new(Reader {
            revision: revision.clone(),
        }))
    };
    let catalog = make_catalog(IntegrityStatus::Verified);
    let (_, bundle) = catalog.load_resolved(&query("child")).unwrap();
    assert_eq!(
        bundle.node_payloads.values().next().unwrap()["promptTemplate"],
        "verified prompt"
    );
    let entry = catalog.resolve(&query("fixture")).unwrap();
    fs::create_dir_all(home.join("workflow-state")).unwrap();
    let store = noko_registry::activation::ActivationStore::new(home.join("workflow-state"));
    let locks = noko_flock::LockRegistry::new();
    let mut held = noko_registry::reglock::Held::new();
    held.acquire_activation(&locks, &store.lock_path()).unwrap();
    let origin = noko_registry::activation::OriginId(entry.candidate.origin_id);
    store
        .set(
            &held,
            origin.clone(),
            Some(noko_registry::activation::ActivationRecord {
                reason: "disabled".into(),
            }),
        )
        .unwrap();
    drop(held);
    assert!(catalog.load_resolved(&query("child")).is_err());
    let mut held = noko_registry::reglock::Held::new();
    held.acquire_activation(&locks, &store.lock_path()).unwrap();
    store.set(&held, origin, None).unwrap();
    drop(held);
    let command = serde_json::to_value(&bundle.workflow.nodes[0].kind).unwrap();
    let executable = PathBuf::from(command["command"]["executable"].as_str().unwrap());
    assert_ne!(executable, base.join("run.sh"));
    fs::write(base.join("run.sh"), "changed executable").unwrap();
    assert_eq!(
        fs::read_to_string(&executable).unwrap(),
        "verified executable"
    );
    assert!(catalog.load_resolved(&query("child")).is_err());
    let definition = WorkflowDefinition::materialize(bundle.workflow)
        .unwrap()
        .with_execution_lease(bundle.pinned_execution.unwrap());
    let graph = definition.clone();
    drop(definition);
    assert!(executable.exists());
    drop(graph);
    assert!(!executable.exists());
    assert!(
        make_catalog(IntegrityStatus::Unverified)
            .load_resolved(&query("child"))
            .is_err()
    );
}
