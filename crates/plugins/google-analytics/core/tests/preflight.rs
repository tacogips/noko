use noko_plugin_ganalytics_core::{preflight::prepare, tiers::Tier};
use noko_tool_kit::catalog::{Catalog, Operation, OperationKind, TypeRef};
use serde_json::Map;

fn catalog() -> Catalog {
    Catalog {
        provider: "analytics".into(),
        tier: "writer".into(),
        types: vec![],
        operations: vec![Operation {
            name: "gaCreateProperty".into(),
            kind: OperationKind::Mutation,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        }],
    }
}

#[test]
fn preflight_rejects_wrong_tier_and_large_document() {
    let c = catalog();
    let query = "mutation { gaCreateProperty }";
    assert!(prepare(query, Map::new(), &c, Tier::Reader).is_err());
    assert!(prepare(query, Map::new(), &c, Tier::Writer).is_ok());
    assert!(prepare(&" ".repeat(65_537), Map::new(), &c, Tier::Writer).is_err());
    assert!(
        prepare(
            "mutation { gaCreateProperty gaCreateProperty }",
            Map::new(),
            &c,
            Tier::Writer
        )
        .is_err()
    );
}
