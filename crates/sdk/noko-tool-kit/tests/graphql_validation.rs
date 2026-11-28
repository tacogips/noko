use noko_tool_kit::catalog::{
    ArgDef, Catalog, NamedType, NamedTypeKind, Operation, OperationKind, TypeRef,
};
use noko_tool_kit::error::ResourceLimitKind;
use noko_tool_kit::graphql::{ast::GqlValue, parser::parse, validator::validate};
use proptest::prelude::*;
use serde_json::{Map, Value, json};

fn catalog() -> Catalog {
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
#[test]
fn unsupported_documents_are_syntax_errors() {
    for source in [
        "subscription { read }",
        "{ __typename }",
        "{ read @skip }",
        "{ read ...frag }",
        "{ read } { read }",
    ] {
        assert_eq!(parse(source).expect_err(source).code, "SYNTAX");
    }
}
#[test]
fn comment_tokens_are_counted() {
    let document = format!("{}{{ read }}", "# comment\n".repeat(20_000));
    assert_eq!(parse(&document).expect_err("token limit").code, "SYNTAX");
}
#[test]
fn supplied_variable_budget_is_cumulative() {
    let document = parse("query($a: JSON) { read(value: $a) }").expect("valid syntax");
    let mut variables = Map::new();
    let chunks: Vec<Value> = (0..10).map(|_| json!(vec![0; 1000])).collect();
    variables.insert("a".into(), json!(chunks));
    let error = validate(&document, &variables, &catalog()).expect_err("node budget");
    assert_eq!(error.limit, Some(ResourceLimitKind::InputValueNodes));
}
#[test]
fn nested_catalog_defaults_contribute_to_budget() {
    let mut schema = catalog();
    schema.types.push(NamedType {
        name: "Input".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![ArgDef {
                name: "items".into(),
                description: None,
                ty: TypeRef::Named("JSON".into()),
                default_value: Some(json!(vec![vec![0; 1000]; 10])),
            }],
        },
    });
    schema.operations[0].args[0].ty = TypeRef::Named("Input".into());
    schema.operations[0].args[0].default_value = Some(json!({}));
    let document = parse("{ read }").expect("valid syntax");
    let error = validate(&document, &Map::new(), &schema).expect_err("default budget");
    assert_eq!(error.limit, Some(ResourceLimitKind::InputValueNodes));
}
#[test]
fn non_null_variable_can_supply_nullable_argument() {
    let document = parse("query($a: JSON!) { read(value: $a) }").expect("valid syntax");
    let mut variables = Map::new();
    variables.insert("a".into(), json!({"x": 1}));
    assert!(validate(&document, &variables, &catalog()).is_ok());
}
proptest! {
    #[test]
    fn variables_cost_zero_inside_ast(name in "[a-z]{1,20}") {
        let value = GqlValue::List(vec![GqlValue::Variable(name)]);
        prop_assert_eq!(value.node_count(), 1);
    }
}

#[test]
fn duplicate_catalog_defaults_are_counted_once() {
    let mut schema = catalog();
    let arg = &mut schema.operations[0].args[0];
    arg.default_value = Some(json!(vec![vec![0; 600]; 9]));
    let duplicate = arg.clone();
    schema.operations[0].args.push(duplicate);
    let document = parse("{ read }").expect("valid syntax");
    assert!(validate(&document, &Map::new(), &schema).is_ok());
}

#[test]
fn nullable_variable_default_allows_required_argument() {
    let mut schema = catalog();
    schema.operations[0].args[0].ty = TypeRef::NonNull(Box::new(TypeRef::Named("JSON".into())));
    let document = parse("query($a: JSON = 1) { read(value: $a) }").expect("valid syntax");
    assert!(validate(&document, &Map::new(), &schema).is_ok());
    let document = parse("query($a: JSON) { read(value: $a) }").expect("valid syntax");
    assert_eq!(
        validate(&document, &Map::new(), &schema)
            .expect_err("type mismatch")
            .code,
        "VARIABLE_TYPE"
    );
}

#[tokio::test]
async fn nested_input_defaults_reach_resolver() {
    use noko_tool_kit::graphql::runtime::{Resolver, ResolverFuture, ResolverMap, Runtime};
    use std::{collections::BTreeMap, sync::Arc};
    struct Echo;
    impl Resolver for Echo {
        fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async move { Ok(arguments.get("value").cloned().unwrap_or(Value::Null)) })
        }
    }
    let mut schema = catalog();
    schema.types.push(NamedType {
        name: "Input".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![ArgDef {
                name: "items".into(),
                description: None,
                ty: TypeRef::List(Box::new(TypeRef::Named("Int".into()))),
                default_value: Some(json!(3)),
            }],
        },
    });
    schema.operations[0].args[0].ty = TypeRef::Named("Input".into());
    schema.operations[0].result_type = Some(TypeRef::Named("JSON".into()));
    let mut resolvers: ResolverMap = BTreeMap::new();
    resolvers.insert((OperationKind::Query, "read".into()), Arc::new(Echo));
    let runtime = Runtime::new(schema.clone(), schema, resolvers).expect("resolver exists");
    let result = runtime
        .execute("query($a: Input = {}) { read(value: $a) }", &Map::new())
        .await;
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.data, Some(json!({"read": {"items": [3]}})));
}

#[test]
fn nested_enum_literals_and_variable_types_are_checked() {
    let mut schema = catalog();
    schema.types.push(NamedType {
        name: "Color".into(),
        description: None,
        kind: NamedTypeKind::Enumeration {
            values: vec!["RED".into()],
        },
    });
    schema.types.push(NamedType {
        name: "Input".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![ArgDef {
                name: "colors".into(),
                description: None,
                ty: TypeRef::List(Box::new(TypeRef::Named("Color".into()))),
                default_value: None,
            }],
        },
    });
    schema.operations[0].args[0].ty = TypeRef::Named("Input".into());
    let quoted = parse("{ read(value: {colors: [\"RED\"]}) }").expect("syntax");
    assert_eq!(
        validate(&quoted, &Map::new(), &schema)
            .expect_err("quoted enum")
            .code,
        "VARIABLE_TYPE"
    );
    let inline = parse("{ read(value: {colors: [RED]}) }").expect("syntax");
    assert!(validate(&inline, &Map::new(), &schema).is_ok());
    let valid = parse("query($x: Color!) { read(value: {colors: [$x]}) }").expect("syntax");
    let mut vars = Map::new();
    vars.insert("x".into(), json!("RED"));
    assert!(validate(&valid, &vars, &schema).is_ok());
    let wrong = parse("query($x: String!) { read(value: {colors: [$x]}) }").expect("syntax");
    assert_eq!(
        validate(&wrong, &vars, &schema)
            .expect_err("incompatible variable")
            .code,
        "VARIABLE_TYPE"
    );
}

#[test]
fn missing_nested_variable_is_omitted_for_input_default() {
    let mut schema = catalog();
    schema.types.push(NamedType {
        name: "Input".into(),
        description: None,
        kind: NamedTypeKind::InputObject {
            input_fields: vec![ArgDef {
                name: "item".into(),
                description: None,
                ty: TypeRef::Named("Int".into()),
                default_value: Some(json!(3)),
            }],
        },
    });
    schema.operations[0].args[0].ty = TypeRef::Named("Input".into());
    let document = parse("query($x: Int) { read(value: {item: $x}) }").expect("syntax");
    assert!(validate(&document, &Map::new(), &schema).is_ok());
    let value = noko_tool_kit::graphql::coerce::value_to_json(
        &document.fields[0].arguments[0].1,
        &Map::new(),
    )
    .expect("coerce");
    let value = noko_tool_kit::graphql::coerce::materialize(
        value,
        &schema.operations[0].args[0].ty,
        &schema,
    )
    .expect("defaults");
    assert_eq!(value, json!({"item": 3}));
}
