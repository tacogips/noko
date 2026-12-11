#![cfg(unix)]
//! Cross-workflow callee precedence, as in Riela's
//! `FileSystemWorkflowBundleResolver`: authored workflows (project, then user),
//! installed packages (project, then user), then the mutable registry.
use noko_fsafe::Root;
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    catalog::{Catalog, CatalogError, CatalogPackage, CatalogScope, PackageReader, ParentPackages},
    mutable::MutableRegistry,
};
use noko_workflow::model::NodeId;
use serde_json::json;
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Arc,
};

struct Installed(CatalogPackage);
impl PackageReader for Installed {
    fn read_verified(&self, _: &CatalogPackage, _: &str) -> Result<Vec<u8>, CatalogError> {
        Err(CatalogError::InvalidSource)
    }
    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        _: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        visit(&Root::open(&package.root, true, None)?)
    }
}
impl ParentPackages for Installed {
    fn installed(&self) -> Vec<CatalogPackage> {
        vec![self.0.clone()]
    }
}

fn workflow(directory: &Path, model: &str) {
    fs::create_dir_all(directory.join("nodes")).unwrap();
    fs::write(
        directory.join("workflow.json"),
        json!({"workflowId":"callee", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}]})
        .to_string(),
    )
    .unwrap();
    fs::write(
        directory.join("nodes/worker.json"),
        json!({"id":"worker", "executionBackend":"codex-agent", "model":model}).to_string(),
    )
    .unwrap();
}

fn installed(root: &Path, name: &str, scope: CatalogScope) -> Arc<Installed> {
    let package = root.join("packages").join(name);
    workflow(&package.join("workflows/callee"), name);
    Arc::new(Installed(CatalogPackage {
        scope,
        root: package,
        manifest: PackageManifestView {
            name: name.into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: "callee".into(),
                path: PathBuf::from("workflows/callee"),
            }],
            integrity: IntegrityStatus::Verified,
            plugin_actions: vec![],
        },
    }))
}

/// A catalog whose only `callee` is in the mutable registry.
fn fixture() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let registry = root.join("home/temporary-workflows");
    for directory in [".registry-state/locks", ".registry-state/transactions"] {
        fs::create_dir_all(registry.join(directory)).unwrap();
    }
    for directory in [".registry-state", ".registry-state/transactions"] {
        fs::set_permissions(registry.join(directory), fs::Permissions::from_mode(0o700)).unwrap();
    }
    fs::create_dir_all(root.join("project")).unwrap();
    fs::create_dir_all(root.join("tmp")).unwrap();
    workflow(&registry.join("callee"), "mutable");
    (temp, root)
}

fn catalog(root: &Path) -> Catalog {
    let home = root.join("home");
    let registry = MutableRegistry::new(home.join("temporary-workflows"), root.join("tmp"));
    Catalog::new(root.join("project"), home, registry)
}

fn selected(catalog: &Catalog) -> String {
    let (_, bundle) = catalog.load_callee("callee").unwrap();
    bundle.node_payloads[&NodeId::new("worker").unwrap()]["model"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
fn installed_packages_precede_the_mutable_registry_project_first() {
    let (_temp, root) = fixture();
    assert_eq!(selected(&catalog(&root)), "mutable");
    let user = installed(&root, "user-package", CatalogScope::User);
    let project = installed(&root, "project-package", CatalogScope::Project);
    assert_eq!(
        selected(&catalog(&root).with_parent_packages(user.clone())),
        "user-package"
    );
    assert_eq!(
        selected(
            &catalog(&root)
                .with_parent_packages(user)
                .with_project_packages(project)
        ),
        "project-package"
    );
}

#[test]
fn authored_workflows_precede_installed_packages_project_first() {
    let (_temp, root) = fixture();
    let packaged = || {
        catalog(&root)
            .with_parent_packages(installed(&root, "user-package", CatalogScope::User))
            .with_project_packages(installed(&root, "project-package", CatalogScope::Project))
    };
    workflow(&root.join("home/workflows/callee"), "user-authored");
    assert_eq!(selected(&packaged()), "user-authored");
    workflow(
        &root.join("project/.noko/workflows/callee"),
        "project-authored",
    );
    assert_eq!(selected(&packaged()), "project-authored");
}
