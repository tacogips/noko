use noko_plugin_ganalytics_core::{preflight::prepare, tiers::Tier};
use noko_plugin_ganalytics_read::catalog::reader_catalog;
use serde_json::json;

#[test]
fn reader_schema_accepts_report_inputs_and_nested_results() {
    let catalog = reader_catalog();
    assert!(catalog.validate().is_empty(), "{:?}", catalog.validate());
    let variables = json!({"request": {"dimensions": [{"name": "country"}], "metrics": [{"name": "sessions"}]}});
    let document = "query R($request: GAReportRequestInput!) { gaRunReport(property: \"properties/123\", request: $request) { rowCount dimensionHeaders { name } rows } }";
    assert!(
        prepare(
            document,
            variables.as_object().unwrap().clone(),
            &catalog,
            Tier::Reader
        )
        .is_ok()
    );
}

#[test]
fn reader_schema_accepts_tag_manager_connection_selections() {
    let catalog = reader_catalog();
    let document = "{ gtmTags(parent: \"accounts/1/containers/2/workspaces/3\") { nodes { name tagId } pageInfo { nextPageToken } } }";
    assert!(prepare(document, Default::default(), &catalog, Tier::Reader).is_ok());
}

#[test]
fn every_reader_query_exposes_a_typed_result() {
    let catalog = reader_catalog();
    assert_eq!(catalog.operations.len(), 119);
    for operation in &catalog.operations {
        let result = operation.result_type.as_ref().expect("result type");
        assert_ne!(
            result.named(),
            "JSON",
            "{} lacks a typed result",
            operation.name
        );
        assert!(
            catalog.named_type(result.named()).is_some(),
            "{} names a missing result type",
            operation.name
        );
    }
}
