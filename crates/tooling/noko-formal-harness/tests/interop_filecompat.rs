use std::{fs, path::Path};

#[test]
fn retained_captured_files_decode_with_noko() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/golden/interop/f-filecompat")
        .canonicalize()
        .unwrap();
    let workflow = noko_formal_harness::interop::filecompat::read_workflow(&root.join("workflow"));
    assert!(workflow.is_ok(), "{workflow:?}");
    let manifest =
        fs::read(root.join("registry/packages/interop-filecompat/riela-package.json")).unwrap();
    assert_eq!(
        noko_formal_harness::interop::filecompat::read_manifest(&manifest)
            .unwrap()
            .name,
        "interop-filecompat"
    );
    let index =
        noko_pkg::index::read_subset(&fs::read(root.join("registry/registry-index.json")).unwrap())
            .unwrap();
    assert!(
        index
            .packages
            .iter()
            .any(|p| p.name == "interop-filecompat")
    );
    let addon =
        noko_formal_harness::interop::filecompat::read_workflow(&root.join("addon-workflow"));
    let addon = addon.unwrap();
    let plugin_ids: Vec<_> = addon
        .nodes
        .iter()
        .filter_map(|node| match &node.kind {
            noko_workflow::model::NodeKind::Plugin(plugin) => Some(plugin.plugin_id.as_str()),
            _ => None,
        })
        .collect();
    // Legacy riela/ names are normalized to the canonical noko/ namespace.
    assert!(plugin_ids.contains(&"noko/time-signal"));
    assert!(plugin_ids.contains(&"noko/chat-reply-worker"));
    let validation: serde_json::Value =
        serde_json::from_slice(&fs::read(root.join("workflow-validation.json")).unwrap()).unwrap();
    assert_eq!(validation["valid"], true);
}

#[test]
fn superseded_and_unobservable_cases_remain_explicit() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../testdata/golden/interop/f-filecompat/cases.json");
    let cases: serde_json::Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    for id in [
        "recording-mechanism-mode-path",
        "session-lock-exclusion",
        "distributed-worker-files",
    ] {
        let case = cases["cases"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["id"] == id)
            .unwrap();
        assert!(matches!(
            case["status"].as_str(),
            Some("unobservable" | "superseded")
        ));
        assert!(case["decision"].as_str().unwrap().contains("D25"));
    }
}
