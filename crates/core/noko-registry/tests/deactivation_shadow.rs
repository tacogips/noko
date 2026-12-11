//! A deactivated source never exposes a lower-ranked shadow, and resolution
//! leaves the workflow home untouched.
#![cfg(unix)]

use noko_flock::LockRegistry;
use noko_fsafe::Root;
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    activation::{ActivationRecord, ActivationStore, OriginId},
    catalog::{
        Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader, ResolveError,
        WorkflowQuery, WorkflowScope,
    },
    compact::{CompactStorageError, SpecialistCatalog},
    mutable::MutableRegistry,
    reglock::Held,
};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

struct Reader;

impl PackageReader for Reader {
    fn read_verified(
        &self,
        package: &CatalogPackage,
        _workflow_id: &str,
    ) -> Result<Vec<u8>, CatalogError> {
        Ok(Root::open(&package.root, true, None)?.read_file("flow/workflow.json", 4096)?)
    }

    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        _workflow_id: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        visit(&Root::open(&package.root, true, None)?)
    }
}

fn query(name: &str) -> WorkflowQuery {
    WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: name.into(),
        origin_id: None,
        include_deactivated: false,
    }
}

fn write_workflow(directory: &Path, definition: &str) {
    fs::create_dir_all(directory).unwrap();
    fs::write(directory.join("workflow.json"), definition).unwrap();
}

fn package(base: &Path, name: &str, workflow_id: &str) -> CatalogPackage {
    let root = base.join("installed").join(name);
    write_workflow(
        &root.join("flow"),
        &format!(r#"{{"id":"{workflow_id}","nodes":[]}}"#),
    );
    CatalogPackage {
        scope: CatalogScope::User,
        root,
        manifest: PackageManifestView {
            name: name.into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: workflow_id.into(),
                path: PathBuf::from("flow"),
            }],
            integrity: IntegrityStatus::Verified,
            plugin_actions: vec![],
        },
    }
}

fn catalog(base: &Path, temporary: &Path, packages: Vec<CatalogPackage>) -> Catalog {
    let home = base.join("home");
    Catalog::new(
        base.join("project"),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), temporary.to_path_buf()),
    )
    .with_packages(packages)
    .with_package_reader(Arc::new(Reader))
}

fn deactivate(base: &Path, origin: &str) {
    let state = base.join("home/workflow-state");
    fs::create_dir_all(&state).unwrap();
    let activation = ActivationStore::new(state);
    let mut held = Held::new();
    held.acquire_activation(&LockRegistry::new(), &activation.lock_path())
        .unwrap();
    activation
        .set(
            &held,
            OriginId(origin.into()),
            Some(ActivationRecord {
                reason: "test".into(),
            }),
        )
        .unwrap();
}

fn is_deactivated<T: std::fmt::Debug>(result: Result<T, CatalogError>) {
    assert!(
        matches!(
            result,
            Err(CatalogError::Resolve(ResolveError::WorkflowDeactivated))
        ),
        "{result:?}"
    );
}

#[test]
fn every_configured_path_refuses_the_package_shadow_of_a_deactivated_workflow() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    write_workflow(
        &base.join("project/.noko/workflows/shared"),
        r#"{"id":"shared","nodes":[]}"#,
    );
    // The package name matches too, so name and ID selection both see a shadow.
    let catalog = catalog(&base, &base, vec![package(&base, "shared", "shared")]);
    let winner = catalog.resolve(&query("shared")).unwrap();
    SpecialistCatalog::refresh(&catalog, &base.join("project")).unwrap();
    deactivate(&base, &winner.candidate.origin_id);

    is_deactivated(catalog.resolve(&query("shared")));
    is_deactivated(catalog.fetch(&query("shared")));
    is_deactivated(catalog.load_resolved(&query("shared")));
    assert!(matches!(
        SpecialistCatalog::select(&catalog, &base.join("project"), "shared", None),
        Err(CompactStorageError::Registry(CatalogError::Resolve(
            ResolveError::WorkflowDeactivated
        )))
    ));
}

#[test]
fn deactivated_parent_and_node_dependencies_report_deactivation_not_a_shadow() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let authored = base.join("project/.noko/workflows");
    write_workflow(&authored.join("base"), r#"{"id":"base","nodes":[]}"#);
    write_workflow(
        &authored.join("heir"),
        r#"{"id":"heir","extends":"base","nodes":[]}"#,
    );
    write_workflow(
        &authored.join("borrower"),
        r#"{"id":"borrower","nodeRegistry":[{"id":"aa","nodeRef":{"workflowId":"base","nodeId":"bb"}}]}"#,
    );
    let catalog = catalog(&base, &base, vec![package(&base, "base-package", "base")]);
    let parent = catalog.resolve(&query("base")).unwrap();
    catalog.load_resolved(&query("heir")).unwrap();
    deactivate(&base, &parent.candidate.origin_id);

    is_deactivated(catalog.load_resolved(&query("heir")));
    is_deactivated(catalog.load_resolved(&query("borrower")));
}

#[test]
fn unknown_origin_package_does_not_shadow_a_deactivated_higher_rank() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let project = base.join("project");
    write_workflow(
        &project.join(".noko/workflows/shared"),
        r#"{"id":"shared","nodes":[]}"#,
    );
    let missing = package(&base, "gone", "shared");
    fs::remove_dir_all(&missing.root).unwrap();
    let catalog = catalog(&base, &base, vec![missing]);
    let winner = SpecialistCatalog::refresh(&catalog, &project)
        .unwrap()
        .remove(0);
    deactivate(&base, &winner.card.origin_id);

    let selected = SpecialistCatalog::select(&catalog, &project, "shared", None);
    assert!(
        matches!(
            selected,
            Err(CompactStorageError::Registry(CatalogError::Resolve(
                ResolveError::WorkflowDeactivated
            )))
        ),
        "{selected:?}"
    );
}

#[test]
fn package_parent_resolution_never_creates_a_missing_home() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    write_workflow(
        &base.join("project/.noko/workflows/heir"),
        r#"{"id":"heir","extends":"base","nodes":[]}"#,
    );
    let home = base.join("home");
    for temporary in [home.clone(), home.join("tmp"), base.join("absent-tmp")] {
        let catalog = catalog(&base, &temporary, vec![package(&base, "base", "base")]);
        catalog.resolve(&query("heir")).unwrap();
        catalog.fetch(&query("heir")).unwrap();
        let (_, bundle) = catalog.load_resolved(&query("heir")).unwrap();
        assert!(bundle.pinned_execution.is_some());
        assert!(!home.exists(), "{temporary:?}");
        assert!(!base.join("absent-tmp").exists());
    }
}

#[test]
fn package_snapshots_stay_outside_an_existing_home() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let home = base.join("home");
    let scratch = base.join("scratch");
    fs::create_dir(&home).unwrap();
    fs::create_dir(&scratch).unwrap();
    let alias = base.join("alias");
    std::os::unix::fs::symlink(&home, &alias).unwrap();
    let names = |directory: &Path| -> Vec<_> {
        fs::read_dir(directory)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect()
    };
    for (temporary, retained) in [(&home, 0), (&alias, 0), (&scratch, 1)] {
        let catalog = catalog(&base, temporary, vec![package(&base, "base", "base")]);
        let (_, bundle) = catalog.load_resolved(&query("base")).unwrap();
        // The snapshot is still retained here, so any capture would be visible.
        assert!(bundle.pinned_execution.is_some());
        assert!(names(&home).is_empty(), "{:?}", names(&home));
        assert_eq!(names(&scratch).len(), retained);
        drop(bundle);
        assert!(names(&scratch).is_empty());
    }
}
