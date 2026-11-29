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

#[test]
fn phase_five_rejects_forbidden_normal_closures() {
    let cases: &[(&str, &[&str])] = &[
        (
            "noko-retention",
            &["noko-work", "noko-dirtxn", "noko-registry", "noko-pkg"],
        ),
        (
            "noko-dirtxn",
            &[
                "noko-work",
                "noko-retention",
                "noko-registry",
                "noko-pkg",
                "noko-memory",
                "noko-sqlitex",
                "rusqlite",
                "libsqlite3-sys",
                "noko-store-sqlite",
            ],
        ),
        (
            "noko-registry",
            &[
                "noko-work",
                "noko-retention",
                "noko-pkg",
                "noko-memory",
                "noko-sqlitex",
                "rusqlite",
                "libsqlite3-sys",
                "noko-store-sqlite",
            ],
        ),
        (
            "noko-work",
            &["noko-dirtxn", "noko-registry", "noko-pkg", "noko-retention"],
        ),
        ("noko-pkg", &["noko-work", "noko-retention"]),
    ];
    for (owner, dependencies) in cases {
        for dep in *dependencies {
            let found = violations(&graph(owner, &[], &["middle", dep]));
            assert_eq!(found.len(), 1, "{owner} -> {dep}: {found:?}");
            assert!(found[0].contains(dep));
        }
        assert!(violations(&graph(owner, dependencies, &[])).is_empty());
        assert_eq!(violations(&graph(owner, &[], &["noko-plugin"])).len(), 1);
    }
    assert!(violations(&graph("noko-pkg", &[], &["noko-registry", "noko-dirtxn"])).is_empty());
    assert!(violations(&graph("noko-registry", &[], &["noko-dirtxn"])).is_empty());
}

#[test]
fn phase_five_rejects_plugins_by_workspace_path() {
    for owner in [
        "noko-work",
        "noko-dirtxn",
        "noko-retention",
        "noko-registry",
        "noko-pkg",
    ] {
        let mut plugin = package("custom-plugin", &[]);
        plugin.path = "crates/plugins/custom/plugin".into();
        let graph = WorkspaceGraph::with_normal_closures(
            vec![package(owner, &[]), plugin],
            BTreeMap::from([(owner.into(), BTreeSet::from(["custom-plugin".into()]))]),
        );
        assert_eq!(violations(&graph).len(), 1, "{owner}");
    }
}

#[test]
fn phase_four_rejects_all_phase_five_crates() {
    for owner in [
        "noko-workflow",
        "noko-memory",
        "noko-session",
        "noko-store-sqlite",
        "noko-loop",
        "noko-runner",
        "noko-distributed",
        "noko-specialist",
        "noko-observe",
        "noko-surface",
    ] {
        for dep in ["noko-work", "noko-dirtxn", "noko-registry", "noko-pkg"] {
            let found = violations(&graph(owner, &[], &[dep]));
            assert_eq!(found.len(), 1, "{owner} -> {dep}: {found:?}");
        }
    }
}

#[test]
fn phase_five_synthetic_fallback_follows_transitive_edges() {
    let graph = WorkspaceGraph::new(vec![
        package("noko-retention", &["middle"]),
        package("middle", &["noko-dirtxn"]),
    ]);
    let found = violations(&graph);
    assert_eq!(found.len(), 1);
    assert!(found[0].contains("noko-dirtxn"));
}

#[test]
fn live_phase_five_normal_closures_respect_topology() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap();
    let graph = WorkspaceGraph::load(root).unwrap();
    for owner in ["noko-dirtxn", "noko-registry"] {
        for dep in [
            "rusqlite",
            "libsqlite3-sys",
            "noko-sqlitex",
            "noko-memory",
            "noko-store-sqlite",
        ] {
            assert!(
                !graph.normal_closures[owner].contains(dep),
                "{owner} -> {dep}"
            );
        }
    }
    for dep in ["noko-work", "noko-dirtxn", "noko-registry", "noko-pkg"] {
        assert!(
            !graph.normal_closures["noko-retention"].contains(dep),
            "noko-retention -> {dep}"
        );
    }
}
