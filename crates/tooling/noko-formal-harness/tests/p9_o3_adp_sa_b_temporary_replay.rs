#[allow(dead_code)]
mod common;

#[test]
fn replay_services_slice_vectors() {
    let dir = common::workspace().join("testdata/formal");
    let modules = [
        "Services.ApiKeyAdmission",
        "Services.ExecutionAdmission",
        "Services.HttpAdmission",
        "Services.RetainedScopePolicy",
        "Services.ServingAdmission",
        "Services.PluginGraphqlAdmission",
        "Services.MediaToolContainer",
        "Services.TaskKnowledgeModel",
    ];
    let failures: Vec<_> = modules
        .iter()
        .filter_map(|module| {
            noko_formal_harness::vectors::replay_vectors(&dir.join(format!("{module}.jsonl")))
                .err()
                .map(|error| format!("{module}: {error}"))
        })
        .collect();
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}
