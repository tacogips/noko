use noko_archtest::{
    RuleId, check_workspace,
    metadata::{Package, WorkspaceGraph},
    rules,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

fn package(name: &str, dependencies: &[&str]) -> Package {
    Package {
        name: name.into(),
        path: format!("crates/core/{name}").into(),
        dependencies: dependencies.iter().map(|s| (*s).into()).collect(),
    }
}
fn violations(graph: &WorkspaceGraph) -> Vec<String> {
    rules::check_graph(graph)
        .into_iter()
        .filter(|v| v.rule == RuleId::CoreIsolation)
        .map(|v| v.message)
        .collect()
}
fn graph(name: &str, dependencies: &[&str], closure: &[&str]) -> WorkspaceGraph {
    WorkspaceGraph::with_normal_closures(
        vec![package(name, dependencies)],
        BTreeMap::from([(
            name.into(),
            closure.iter().map(|s| (*s).into()).collect::<BTreeSet<_>>(),
        )]),
    )
}

#[test]
fn surface_requires_empty_normal_closure() {
    for dep in ["serde_json", "noko-workflow"] {
        assert_eq!(violations(&graph("noko-surface", &[], &[dep])).len(), 1);
    }
    assert!(violations(&graph("noko-surface", &[], &[])).is_empty());
}

#[test]
fn runner_and_observe_forbid_storage_transitively() {
    for dep in [
        "noko-store-sqlite",
        "noko-sqlitex",
        "rusqlite",
        "libsqlite3-sys",
        "noko-memory",
        "noko-bot",
    ] {
        let v = violations(&graph("noko-runner", &[], &["middle", dep]));
        assert_eq!(v.len(), 1, "{dep}: {v:?}");
        assert!(v[0].contains(dep));
    }
    for dep in [
        "noko-store-sqlite",
        "noko-sqlitex",
        "rusqlite",
        "libsqlite3-sys",
    ] {
        let v = violations(&graph("noko-observe", &[], &["middle", dep]));
        assert_eq!(v.len(), 1, "{dep}: {v:?}");
        assert!(v[0].contains(dep));
    }
}

#[test]
fn explicit_empty_normal_closure_excludes_development_dependencies() {
    assert!(
        violations(&graph(
            "noko-runner",
            &["noko-store-sqlite", "noko-memory"],
            &[]
        ))
        .is_empty()
    );
}

#[test]
fn synthetic_graph_fallback_follows_transitive_dependencies() {
    let graph = WorkspaceGraph::new(vec![
        package("noko-runner", &["middle"]),
        package("middle", &["rusqlite"]),
    ]);
    assert_eq!(violations(&graph).len(), 1);
}

#[test]
fn live_workspace_has_no_boundary_violations() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let found = check_workspace(root).unwrap();
    assert!(found.is_empty(), "{found:#?}");
}

#[test]
fn loaded_metadata_follows_normal_edges_and_excludes_dev_edges() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let graph = WorkspaceGraph::load(root).unwrap();
    let runner = &graph.normal_closures["noko-runner"];
    assert!(runner.contains("serde_json"));
    assert!(!runner.contains("noko-memory"));
    assert!(!runner.contains("noko-store-sqlite"));
    let specialist = &graph.normal_closures["noko-specialist"];
    assert!(specialist.contains("rusqlite"));
    assert!(specialist.contains("libsqlite3-sys"));
    assert!(graph.normal_closures["noko-surface"].is_empty());
}
