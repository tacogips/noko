//! Parent lookup and loading for object-form `extends`.
use noko_fsafe::Root;
use noko_registry::{
    IntegrityStatus, PackageKind, PackageManifestView, WorkflowEntry,
    bundle::resolved::ResolvedBundle,
    catalog::{
        Catalog, CatalogError, CatalogPackage, CatalogScope, DirectSource, PackageReader,
        ParentPackages, WorkflowQuery, WorkflowScope,
    },
    mutable::MutableRegistry,
};
use noko_workflow::model::{NodeId, WorkflowId};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        fs::create_dir_all(root.join("project")).unwrap();
        fs::create_dir_all(root.join("home")).unwrap();
        Self { _temp: temp, root }
    }
    fn user(&self, id: &str) -> PathBuf {
        self.root.join("home/workflows").join(id)
    }
    fn project(&self, id: &str) -> PathBuf {
        self.root.join("project/.noko/workflows").join(id)
    }
    fn catalog(&self) -> Catalog {
        let home = self.root.join("home");
        let registry =
            MutableRegistry::new(home.join("temporary-workflows"), self.root.join("tmp"));
        Catalog::new(self.root.join("project"), home, registry)
    }
}

fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn plain(directory: &Path, id: &str, model: &str) {
    write(
        &directory.join("workflow.json"),
        &json!({"workflowId":id, "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}]}),
    );
    write(
        &directory.join("nodes/worker.json"),
        &json!({"id":"worker", "executionBackend":"codex-agent", "model":model}),
    );
}

fn derived(directory: &Path, id: &str, base: &str, patch: Value) {
    write(
        &directory.join("workflow.json"),
        &json!({"workflowId":id, "extends":{"workflowId":base, "agentNodePatch":patch}}),
    );
}

fn load(catalog: &Catalog, name: &str) -> Result<ResolvedBundle, CatalogError> {
    catalog
        .load_resolved(&WorkflowQuery {
            name: name.into(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        })
        .map(|(_, bundle)| bundle)
}

fn worker(bundle: &ResolvedBundle) -> &Value {
    &bundle.node_payloads[&NodeId::new("worker").unwrap()]
}

#[test]
fn user_child_resolves_its_parent_in_the_user_scope() {
    let fixture = Fixture::new();
    plain(&fixture.user("base"), "base", "user-model");
    derived(
        &fixture.user("child"),
        "child",
        "base",
        json!({"effort":"high"}),
    );
    let bundle = load(&fixture.catalog(), "child").unwrap();
    assert_eq!(bundle.workflow.id.as_str(), "child");
    assert_eq!(worker(&bundle)["model"], "user-model");
    assert_eq!(worker(&bundle)["effort"], "high");
    assert_eq!(bundle.configured_workflow_directory, fixture.user("child"));

    // A higher-ranked project workflow does not shadow a user child's parent.
    plain(&fixture.project("base"), "base", "project-model");
    let bundle = load(&fixture.catalog(), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "user-model");
    fs::remove_dir_all(fixture.user("base")).unwrap();
    assert!(load(&fixture.catalog(), "child").is_err());
}

#[test]
fn project_child_resolves_its_parent_in_the_user_scope() {
    let fixture = Fixture::new();
    plain(&fixture.user("base"), "base", "user-model");
    plain(&fixture.project("base"), "base", "project-model");
    derived(&fixture.project("local"), "local", "base", json!({}));
    let bundle = load(&fixture.catalog(), "local").unwrap();
    assert_eq!(worker(&bundle)["model"], "user-model");

    // A project-only parent is not found.
    fs::remove_dir_all(fixture.user("base")).unwrap();
    let error = load(&fixture.catalog(), "local").unwrap_err();
    assert!(
        error.to_string().contains("extends missing base 'base'"),
        "{error}"
    );
}

#[test]
fn derived_parent_of_a_string_form_chain_stays_in_the_user_scope() {
    let fixture = Fixture::new();
    plain(&fixture.project("base"), "base", "project-model");
    derived(&fixture.project("middle"), "middle", "base", json!({}));
    write(
        &fixture.project("native").join("workflow.json"),
        &json!({"id":"native", "extends":"middle"}),
    );
    // The string-form child finds its project parent, whose base must not.
    let error = load(&fixture.catalog(), "native").unwrap_err();
    assert!(
        error.to_string().contains("extends missing base 'base'"),
        "{error}"
    );
    plain(&fixture.user("base"), "base", "user-model");
    let bundle = load(&fixture.catalog(), "native").unwrap();
    assert_eq!(worker(&bundle)["model"], "user-model");
}

#[test]
fn direct_definition_uses_its_sibling_before_the_user_scope() {
    let fixture = Fixture::new();
    plain(&fixture.user("base"), "base", "installed");
    let definitions = fixture.root.join("definitions");
    derived(&definitions.join("child"), "child", "base", json!({}));
    let direct = || {
        fixture.catalog().with_direct_sources(vec![DirectSource {
            scope: CatalogScope::Project,
            name: "child".into(),
            directory: definitions.join("child"),
        }])
    };
    assert_eq!(
        worker(&load(&direct(), "child").unwrap())["model"],
        "installed"
    );
    plain(&definitions.join("base"), "base", "sibling");
    assert_eq!(
        worker(&load(&direct(), "child").unwrap())["model"],
        "sibling"
    );
    // A sibling with another identity fails instead of falling back.
    plain(&definitions.join("base"), "other", "sibling");
    assert!(load(&direct(), "child").is_err());
}

#[test]
fn chains_compose_and_cycles_are_rejected() {
    let fixture = Fixture::new();
    plain(&fixture.user("base"), "base", "m0");
    derived(
        &fixture.user("middle"),
        "middle",
        "base",
        json!({"model":"m1", "effort":"low"}),
    );
    derived(
        &fixture.user("leaf"),
        "leaf",
        "middle",
        json!({"effort":"high"}),
    );
    let bundle = load(&fixture.catalog(), "leaf").unwrap();
    assert_eq!(worker(&bundle)["model"], "m1");
    assert_eq!(worker(&bundle)["effort"], "high");

    // A string-form child keeps the payloads of a derived parent.
    write(
        &fixture.user("native").join("workflow.json"),
        &json!({"id":"native", "extends":"middle"}),
    );
    let bundle = load(&fixture.catalog(), "native").unwrap();
    assert_eq!(bundle.workflow.id.as_str(), "native");
    assert_eq!(worker(&bundle)["model"], "m1");

    derived(&fixture.user("one"), "one", "two", json!({}));
    derived(&fixture.user("two"), "two", "one", json!({}));
    let error = load(&fixture.catalog(), "one").unwrap_err();
    assert!(error.to_string().contains("cycle"), "{error}");
    derived(&fixture.user("self"), "self", "self", json!({}));
    assert!(load(&fixture.catalog(), "self").is_err());
}

#[test]
fn invalid_declaration_is_listed_and_reports_its_diagnostic() {
    let fixture = Fixture::new();
    plain(&fixture.user("base"), "base", "m");
    derived(
        &fixture.user("child"),
        "child",
        "base",
        json!({"unknown":true}),
    );
    let catalog = fixture.catalog();
    assert!(
        catalog
            .list()
            .unwrap()
            .iter()
            .any(|e| e.workflow_id == "child")
    );
    let error = load(&catalog, "child").unwrap_err().to_string();
    assert!(error.contains("/extends/agentNodePatch"), "{error}");
}

struct Reader;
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
        visit(&Root::open(&package.root, true, None)?)
    }
}

fn package(fixture: &Fixture, name: &str, id: &str, scope: CatalogScope) -> CatalogPackage {
    CatalogPackage {
        scope,
        root: fixture.root.join("packages").join(name),
        manifest: PackageManifestView {
            name: name.into(),
            version: "1".into(),
            kind: PackageKind::Workflow,
            workflows: vec![WorkflowEntry {
                id: id.into(),
                path: PathBuf::from("workflows").join(id),
            }],
            integrity: IntegrityStatus::Verified,
            plugin_actions: vec![],
        },
    }
}

fn package_workflow(fixture: &Fixture, name: &str, id: &str) -> PathBuf {
    fixture
        .root
        .join("packages")
        .join(name)
        .join("workflows")
        .join(id)
}

#[test]
fn parent_may_live_in_another_installed_user_package() {
    let fixture = Fixture::new();
    plain(
        &package_workflow(&fixture, "codex-x", "codex-x"),
        "codex-x",
        "m",
    );
    derived(
        &package_workflow(&fixture, "claude-x", "claude-x"),
        "claude-x",
        "codex-x",
        json!({"executionBackend":"claude-code-agent", "model":"opus"}),
    );
    let catalog = |base_scope| {
        fixture
            .catalog()
            .with_packages(vec![
                package(&fixture, "claude-x", "claude-x", CatalogScope::User),
                package(&fixture, "codex-x", "codex-x", base_scope),
            ])
            .with_package_reader(Arc::new(Reader))
    };
    let bundle = load(&catalog(CatalogScope::User), "claude-x").unwrap();
    assert_eq!(worker(&bundle)["model"], "opus");
    assert_eq!(bundle.package_manifest.unwrap().name, "claude-x");
    assert!(load(&catalog(CatalogScope::Project), "claude-x").is_err());
}

#[test]
fn equal_rank_parent_packages_are_selected_by_package_name() {
    let fixture = Fixture::new();
    derived(&fixture.user("child"), "child", "base", json!({}));
    for (name, model) in [("alpha", "first"), ("beta", "second")] {
        plain(&package_workflow(&fixture, name, "base"), "base", model);
    }
    for order in [["alpha", "beta"], ["beta", "alpha"]] {
        let catalog = fixture
            .catalog()
            .with_packages(
                order
                    .iter()
                    .map(|name| package(&fixture, name, "base", CatalogScope::User))
                    .collect(),
            )
            .with_package_reader(Arc::new(Reader));
        let bundle = load(&catalog, "child").unwrap();
        assert_eq!(worker(&bundle)["model"], "first");
    }
}

struct Installed(Vec<CatalogPackage>);
impl PackageReader for Installed {
    fn read_verified(&self, _: &CatalogPackage, _: &str) -> Result<Vec<u8>, CatalogError> {
        Err(CatalogError::InvalidSource)
    }
    fn with_verified_installation(
        &self,
        package: &CatalogPackage,
        workflow: &str,
        visit: &mut dyn FnMut(&Root) -> Result<(), CatalogError>,
    ) -> Result<(), CatalogError> {
        Reader.with_verified_installation(package, workflow, visit)
    }
}
impl ParentPackages for Installed {
    fn installed(&self) -> Vec<CatalogPackage> {
        self.0.clone()
    }
}

#[test]
fn installed_parent_packages_serve_only_derived_parents() {
    let fixture = Fixture::new();
    derived(&fixture.user("child"), "child", "base", json!({}));
    for (name, model) in [("beta", "second"), ("alpha", "first")] {
        plain(&package_workflow(&fixture, name, "base"), "base", model);
    }
    let installed = || {
        Arc::new(Installed(
            ["beta", "alpha"]
                .iter()
                .map(|name| package(&fixture, name, "base", CatalogScope::User))
                .collect(),
        ))
    };
    let catalog = || fixture.catalog().with_parent_packages(installed());
    assert!(
        catalog()
            .list()
            .unwrap()
            .iter()
            .all(|entry| entry.workflow_id != "base")
    );
    assert!(load(&catalog(), "base").is_err());
    let bundle = load(&catalog(), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "first");
    assert!(bundle.pinned_execution.is_some());

    let id = WorkflowId::new("base").unwrap();
    let parent = catalog().open_derived_parent(None, &id).unwrap();
    assert!(!parent.from_sibling);
    assert!(parent.pinned_execution.is_some());
    assert!(fixture.catalog().open_derived_parent(None, &id).is_err());

    // A user authored workflow still precedes any package.
    plain(&fixture.user("base"), "base", "authored");
    let bundle = load(&catalog(), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "authored");
}

/// A node that borrows `shared-worker` from another workflow.
fn borrowing(directory: &Path, id: &str, lender: &str) {
    write(
        &directory.join("workflow.json"),
        &json!({"workflowId":id,
            "nodes":[{"id":"worker",
                "nodeRef":{"workflowId":lender, "nodeId":"shared-worker"}}],
            "steps":[{"id":"worker", "nodeId":"worker"}]}),
    );
}

fn lender(directory: &Path, id: &str, model: &str) {
    write(
        &directory.join("workflow.json"),
        &json!({"workflowId":id,
            "nodes":[{"id":"shared-worker", "nodeFile":"nodes/shared-worker.json"}],
            "steps":[{"id":"shared-worker", "nodeId":"shared-worker"}]}),
    );
    write(
        &directory.join("nodes/shared-worker.json"),
        &json!({"id":"shared-worker", "executionBackend":"codex-agent", "model":model}),
    );
}

#[test]
fn installed_parent_node_refs_resolve_among_installed_packages() {
    let fixture = Fixture::new();
    derived(&fixture.user("child"), "child", "base", json!({}));
    borrowing(
        &package_workflow(&fixture, "alpha", "base"),
        "base",
        "lender",
    );
    lender(
        &package_workflow(&fixture, "beta", "lender"),
        "lender",
        "lent",
    );
    let installed = Arc::new(Installed(vec![
        package(&fixture, "alpha", "base", CatalogScope::User),
        package(&fixture, "beta", "lender", CatalogScope::User),
    ]));
    let catalog = || fixture.catalog().with_parent_packages(installed.clone());
    let bundle = load(&catalog(), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "lent");

    // Without an installed parent the same reference does not resolve.
    borrowing(&fixture.user("direct"), "direct", "lender");
    assert!(load(&catalog(), "direct").is_err());
    borrowing(&fixture.user("base"), "base", "lender");
    assert!(load(&catalog(), "child").is_err());

    // An ID the catalog knows is never replaced by an installed workflow.
    fs::remove_dir_all(fixture.user("base")).unwrap();
    lender(&fixture.user("lender"), "lender", "authored");
    let bundle = load(&catalog(), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "authored");
    deactivate(&fixture, &catalog(), "lender");
    assert!(load(&catalog(), "child").is_err());
}

fn deactivate(fixture: &Fixture, catalog: &Catalog, name: &str) {
    let entry = catalog
        .resolve(&WorkflowQuery {
            name: name.into(),
            scope: WorkflowScope::User,
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let mut deactivated = serde_json::Map::new();
    deactivated.insert(entry.candidate.origin_id, json!({"reason":"test"}));
    write(
        &fixture.root.join("home/workflow-state/activation.json"),
        &json!({"schemaVersion":1, "deactivated":deactivated}),
    );
}

#[test]
fn deactivated_authored_workflow_does_not_shadow_an_installed_parent() {
    let fixture = Fixture::new();
    derived(&fixture.user("child"), "child", "base", json!({}));
    plain(&fixture.user("base"), "base", "authored");
    plain(
        &package_workflow(&fixture, "alpha", "base"),
        "base",
        "installed",
    );
    let installed = Arc::new(Installed(vec![package(
        &fixture,
        "alpha",
        "base",
        CatalogScope::User,
    )]));
    deactivate(&fixture, &fixture.catalog(), "base");
    let bundle = load(&fixture.catalog().with_parent_packages(installed), "child").unwrap();
    assert_eq!(worker(&bundle)["model"], "installed");
    assert!(load(&fixture.catalog(), "child").is_err());
}

#[cfg(unix)]
#[test]
fn script_path_does_not_need_the_exec_bit_but_an_executable_does() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = Fixture::new();
    let base = fixture.user("base");
    write(
        &base.join("workflow.json"),
        &json!({"workflowId":"base", "nodes":[{"id":"worker", "nodeFile":"nodes/worker.json"}],
            "steps":[{"id":"worker", "nodeId":"worker"}]}),
    );
    fs::create_dir_all(base.join("scripts")).unwrap();
    let script = base.join("scripts/run.sh");
    fs::write(&script, "#!/bin/sh\n").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o644)).unwrap();
    let node = |key: &str| {
        write(
            &base.join("nodes/worker.json"),
            &json!({"id":"worker", "nodeType":"command",
                "command":{key:"scripts/run.sh"}}),
        );
    };
    derived(&fixture.user("child"), "child", "base", json!({}));

    node("scriptPath");
    let bundle = load(&fixture.catalog(), "child").unwrap();
    assert_eq!(
        worker(&bundle)["command"]["scriptPath"],
        script.to_str().unwrap()
    );
    assert_eq!(
        fs::metadata(&script).unwrap().permissions().mode() & 0o777,
        0o644
    );

    node("executable");
    let error = load(&fixture.catalog(), "child").unwrap_err();
    assert!(
        error.to_string().contains("invalid node payload"),
        "{error}"
    );
}
