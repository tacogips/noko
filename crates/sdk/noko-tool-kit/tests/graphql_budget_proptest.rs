use noko_tool_kit::{
    catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef},
    error::ResourceLimitKind,
    graphql::{GraphqlError, lexer::lex, parser::parse, validator::validate},
};
use proptest::{prelude::*, test_runner::TestCaseResult};
use serde_json::{Map, Value, json};

fn schema() -> Catalog {
    Catalog {
        provider: "test".into(),
        tier: "test".into(),
        types: vec![],
        operations: vec![Operation {
            name: "read".into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![ArgDef {
                name: "value".into(),
                description: None,
                ty: TypeRef::Named("JSON".into()),
                default_value: None,
            }],
            result_type: Some(TypeRef::Named("String".into())),
        }],
    }
}
fn assert_limit(error: GraphqlError, kind: ResourceLimitKind) -> TestCaseResult {
    prop_assert_eq!(error.code, "RESOURCE_LIMIT");
    prop_assert_eq!(error.limit, Some(kind));
    prop_assert!(error.message.contains(&kind.max_value().to_string()));
    Ok(())
}
fn validate_value(value: Value) -> GraphqlError {
    let doc = parse("query($x: JSON) { read(value: $x) }").expect("valid document");
    let mut variables = Map::new();
    variables.insert("x".into(), value);
    validate(&doc, &variables, &schema()).expect_err("over limit")
}
proptest! {
    #[test]
    fn document_bytes_fail_at_parser_entry(extra in 1usize..128) {
        let source = " ".repeat(ResourceLimitKind::DocumentBytes.max_value() + extra);
        prop_assert_eq!(lex(&source).expect_err("document too large").code, "SYNTAX");
    }
    #[test]
    fn tokens_fail_at_lexer(extra in 1usize..30) {
        let source = "#x\n".repeat(ResourceLimitKind::Tokens.max_value() + extra);
        prop_assert_eq!(lex(&source).expect_err("too many tokens").code, "SYNTAX");
    }
    #[test]
    fn variable_depth_reports_own_limit(extra in 1usize..12) {
        let mut value = json!(0);
        for _ in 0..(ResourceLimitKind::Depth.max_value() + extra) { value = Value::Array(vec![value]); }
        assert_limit(validate_value(value), ResourceLimitKind::Depth)?;
    }
    #[test]
    fn variable_container_width_reports_own_limit(extra in 1usize..100) {
        let value = json!(vec![0; ResourceLimitKind::ContainerEntries.max_value() + extra]);
        assert_limit(validate_value(value), ResourceLimitKind::ContainerEntries)?;
    }
    #[test]
    fn cumulative_variable_nodes_report_own_limit(extra in 1usize..10) {
        let value = json!(vec![vec![0; 1000]; 10 + extra]);
        assert_limit(validate_value(value), ResourceLimitKind::InputValueNodes)?;
    }
}
