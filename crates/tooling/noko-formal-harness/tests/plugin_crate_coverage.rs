use noko_archtest::metadata::{Package, WorkspaceGraph};
use noko_formal_harness::{
    adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption},
    adapters, plugin_ledger,
    registry::{RegistryEntry, RegistrySnapshot},
};
use std::path::Path;

#[test]
fn plugin_crate_coverage() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let input =
        std::fs::read_to_string(root.join("formal/plugin-crate-coverage.toml")).expect("ledger");
    let registry =
        RegistrySnapshot::load(&root.join("testdata/formal/registry.json")).expect("registry");
    let graph = WorkspaceGraph::load(&root).expect("workspace graph");
    let report = plugin_ledger::validate(
        &root,
        &input,
        &registry,
        &adapters::grouped_entries(),
        &graph,
    )
    .expect("parse ledger");
    println!(
        "plugin ledger: {} rows; classes {:?}; statuses {:?}; slices {:?}; unratified NeedsHook {}",
        report.classes.values().sum::<usize>(),
        report.classes,
        report.statuses,
        report.slices,
        report.unratified_hooks
    );
    assert!(report.errors.is_empty(), "{}", report.errors.join("\n"));
}

fn call(v: &serde_json::Value) -> Result<serde_json::Value, AdapterError> {
    Ok(v.clone())
}
fn fixture(input: &str, setup: impl FnOnce(&Path), kind: AdapterKind) -> Vec<String> {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    for (path, data) in [
        (
            "crates/plugins/demo/core/Cargo.toml",
            include_str!("fixtures/plugin_ledger/tree/crates/plugins/demo/core/Cargo.toml"),
        ),
        (
            "crates/plugins/demo/core/src/lib.rs",
            include_str!("fixtures/plugin_ledger/tree/crates/plugins/demo/core/src/lib.rs"),
        ),
        (
            "formal/NokoSpec/Plugins/Demo.lean",
            include_str!("fixtures/plugin_ledger/tree/formal/NokoSpec/Plugins/Demo.lean"),
        ),
    ] {
        let target = root.join(path);
        std::fs::create_dir_all(target.parent().unwrap()).unwrap();
        std::fs::write(target, data).unwrap();
    }
    let decisions = root.join("impl-plans/records/p7-decisions.md");
    std::fs::create_dir_all(decisions.parent().unwrap()).unwrap();
    std::fs::write(
        decisions,
        "- D-THROUGHPUT rule 2 on P9-PLUGLEAN-DEMO: residual obligations\n## D-OTHER (decision)\n",
    )
    .unwrap();
    setup(root);
    let registry = RegistrySnapshot {
        version: 1,
        entries: vec![RegistryEntry {
            group: "PluginsDemo".into(),
            module: "Plugins.Demo".into(),
            function: "check".into(),
            args: vec![],
            examples: 1,
        }],
    };
    let entries = [(
        "PluginsDemo",
        AdapterEntry {
            module: "Plugins.Demo",
            function: "check",
            kind,
        },
    )];
    let graph = WorkspaceGraph::new(vec![Package {
        name: "noko-formal-harness".into(),
        path: "harness".into(),
        dependencies: vec!["demo-core".into()],
    }]);
    plugin_ledger::validate(root, input, &registry, &entries, &graph)
        .unwrap()
        .errors
}
const VALID: &str = include_str!("fixtures/plugin_ledger/valid.toml");
fn errors(input: &str) -> Vec<String> {
    fixture(input, |_| {}, AdapterKind::Direct { call })
}
fn expect(input: &str, finding: &str) {
    let errors = errors(input);
    assert!(
        errors.iter().any(|e| e.contains(finding)),
        "expected {finding}: {errors:?}"
    );
}
#[test]
fn valid_fixture() {
    assert!(errors(VALID).is_empty());
}
#[test]
fn residual_requires_decision() {
    let residual = VALID.replace("status = \"modeled\"", "status = \"residual\"");
    expect(&residual, "residual without decision");
    let ratified = residual.replace(
        "status = \"residual\"",
        "status = \"residual\"\ndecision_ref = \"target/IMPL-07/p7-decisions.md#D-THROUGHPUT rule 2: P9-PLUGLEAN-DEMO\"\nobligations = [\"prove demo\"]",
    );
    assert!(errors(&ratified).is_empty());
}
#[test]
fn function_name_must_match_exactly() {
    let input = VALID.replace("lib.rs:check", "lib.rs:chec");
    expect(&input, "missing Rust function");
}
#[test]
fn rows_must_be_sorted_by_path() {
    let extra = VALID.replace("crates/plugins/demo/core", "crates/plugins/aaa/core");
    let row = extra.split_once("[[crate]]").unwrap().1;
    expect(
        &format!("{VALID}\n[[crate]]{row}"),
        "rows not sorted by path",
    );
}
#[test]
fn unknown_fields_are_rejected() {
    assert!(
        toml::from_str::<plugin_ledger::Ledger>(&format!("{VALID}\nstatuz = \"modeled\"\n"))
            .is_err()
    );
    assert!(toml::from_str::<plugin_ledger::Ledger>(&format!("versoin = 1\n{VALID}")).is_err());
    let hook = format!(
        "{VALID}\n[[ratified_needs_hook]]\nentry = \"Plugins.Demo/check\"\ndecision = \"ratified\"\ndecison = \"typo\"\n"
    );
    assert!(toml::from_str::<plugin_ledger::Ledger>(&hook).is_err());
}
macro_rules! failure_case {
    ($name:ident, $file:literal, $finding:literal) => {
        #[test]
        fn $name() {
            expect(
                include_str!(concat!("fixtures/plugin_ledger/", $file, ".toml")),
                $finding,
            );
        }
    };
}
failure_case!(duplicate_row, "duplicate_row", "duplicate row");
failure_case!(missing_row, "missing_row", "missing ledger row");
failure_case!(
    stale_path,
    "stale_path",
    "missing or invalid crate manifest"
);
failure_case!(wrong_package, "wrong_package", "package mismatch");
failure_case!(unknown_class, "unknown_class", "unknown class");
failure_case!(unknown_status, "unknown_status", "unknown status");
failure_case!(bad_exemption, "bad_exemption", "invalid exemption");
failure_case!(exemption_todo, "exemption_todo", "invalid exemption");
failure_case!(
    missing_lists,
    "missing_lists",
    "requires modules and entries"
);
failure_case!(missing_module, "missing_module", "missing module");
failure_case!(missing_entry, "missing_entry", "missing registry entry");
failure_case!(
    missing_function,
    "missing_function",
    "missing Rust function"
);
failure_case!(missing_file, "missing_file", "missing Rust function");
failure_case!(
    missing_dependency,
    "missing_dependency",
    "missing direct harness dependency"
);
failure_case!(invalid_slice, "invalid_slice", "unknown status");
#[test]
fn nonrunnable_entry() {
    let e = fixture(
        include_str!("fixtures/plugin_ledger/nonrunnable.toml"),
        |_| {},
        AdapterKind::Pending,
    );
    assert!(e.iter().any(|s| s.contains("not runnable")));
}
#[test]
fn strict_todo() {
    let e = fixture(
        include_str!("fixtures/plugin_ledger/strict_todo.toml"),
        |_| {},
        AdapterKind::Direct { call },
    );
    assert!(e.iter().any(|s| s.contains("unknown status")));
}
#[test]
fn strict_needs_hook() {
    let kind = AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "demo",
        item: "check",
        why: "fixture",
    });
    let e = fixture(
        include_str!("fixtures/plugin_ledger/strict_hook.toml"),
        |_| {},
        kind,
    );
    assert!(e.iter().any(|s| s.contains("unratified NeedsHook")));
    let input = format!(
        "{}\n[[ratified_needs_hook]]\nentry = \"Plugins.Demo/check\"\ndecision = \"D-P9-NEEDSHOOK-RATIFIED\"\n",
        VALID
    );
    let e = fixture(&input, |_| {}, kind);
    assert!(!e.iter().any(|s| s.contains("unratified NeedsHook")));
    let invalid = input.replace("D-P9-NEEDSHOOK-RATIFIED", "unrelated decision");
    let e = fixture(&invalid, |_| {}, kind);
    assert!(e.iter().any(|s| s.contains("unratified NeedsHook")));
}

#[test]
fn residual_rejects_unresolved_decision_and_missing_obligations() {
    let residual = VALID.replace("status = \"modeled\"", "status = \"residual\"\ndecision_ref = \"target/IMPL-07/p7-decisions.md#D-THROUGHPUT rule 2: P9-PLUGLEAN-UNKNOWN\"");
    expect(&residual, "unresolved decision");
    expect(&residual, "residual without obligations");
}

#[test]
fn ratified_hooks_reject_stale_and_duplicate_entries() {
    let hook = "\n[[ratified_needs_hook]]\nentry = \"Plugins.Demo/check\"\ndecision = \"D-P9-NEEDSHOOK-RATIFIED\"\n";
    expect(&format!("{VALID}{hook}"), "stale NeedsHook");
    let kind = AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "demo",
        item: "check",
        why: "fixture",
    });
    let errors = fixture(&format!("{VALID}{hook}{hook}"), |_| {}, kind);
    assert!(errors.iter().any(|e| e.contains("duplicate NeedsHook")));
}

#[test]
fn populated_non_residual_decision_must_resolve() {
    let input = format!("{VALID}\ndecision_ref = \"target/IMPL-07/p7-decisions.md#D-OTHER\"\n");
    assert!(errors(&input).is_empty());
    expect(
        &input.replace("D-OTHER", "D-OTHER-NOT-REAL"),
        "unresolved decision",
    );
    expect(&input.replace("D-OTHER", "D-OTHE"), "unresolved decision");
}
