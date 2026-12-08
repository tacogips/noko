//! A restricted tier must not be able to tell a privileged definition from an absent one.
use noko_tool_kit::{
    catalog::{
        ArgDef, Catalog, FieldDef, NamedType, NamedTypeKind, Operation, OperationKind, TypeRef,
    },
    envelope::Envelope,
    error::KitError,
    graphql::runtime::{Resolver, ResolverFuture, ResolverMap, Runtime},
};
use serde_json::{Map, Value, json};
use std::sync::Arc;

struct Echo;
impl Resolver for Echo {
    fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async { Ok(Value::String("ok".into())) })
    }
}

fn named(name: &str) -> TypeRef {
    TypeRef::Named(name.into())
}

fn arg(name: &str, ty: TypeRef, default_value: Option<Value>) -> ArgDef {
    ArgDef {
        name: name.into(),
        description: None,
        ty,
        default_value,
    }
}

fn operation(name: &str, kind: OperationKind, args: Vec<ArgDef>, result: &str) -> Operation {
    Operation {
        name: name.into(),
        kind,
        description: None,
        args,
        result_type: Some(named(result)),
    }
}

fn reader_catalog() -> Catalog {
    Catalog {
        provider: "test".into(),
        tier: "reader".into(),
        operations: vec![operation(
            "read",
            OperationKind::Query,
            vec![arg("value", named("JSON"), None)],
            "String",
        )],
        types: vec![],
    }
}

/// The reader catalog plus privileged operations and types.
fn admin_catalog() -> Catalog {
    let mut catalog = reader_catalog();
    catalog.tier = "admin".into();
    catalog.operations.extend([
        operation(
            "purge",
            OperationKind::Query,
            vec![
                arg("id", TypeRef::NonNull(Box::new(named("ID"))), None),
                arg("bulk", named("JSON"), Some(json!(vec![vec![0; 1000]; 11]))),
            ],
            "Secret",
        ),
        operation("destroy", OperationKind::Mutation, vec![], "Secret"),
    ]);
    catalog.types.extend([
        NamedType {
            name: "Secret".into(),
            description: None,
            kind: NamedTypeKind::Object {
                fields: vec![FieldDef {
                    name: "token".into(),
                    description: None,
                    ty: named("String"),
                    args: vec![],
                }],
            },
        },
        NamedType {
            name: "SecretInput".into(),
            description: None,
            kind: NamedTypeKind::InputObject {
                input_fields: vec![arg("flag", named("Boolean"), Some(json!(true)))],
            },
        },
    ]);
    catalog
}

fn runtime(full: Catalog) -> Runtime {
    let mut resolvers = ResolverMap::new();
    resolvers.insert((OperationKind::Query, "read".into()), Arc::new(Echo));
    Runtime::new(full, reader_catalog(), resolvers).expect("reader resolvers supplied")
}

async fn run(full: Catalog, document: &str, variables: &Value) -> Envelope {
    let variables = variables.as_object().cloned().unwrap_or_default();
    runtime(full).execute(document, &variables).await
}

/// The response must not depend on whether the privileged definitions exist at all.
#[tokio::test]
async fn privileged_definitions_are_indistinguishable_from_absent_ones() {
    let none = json!({});
    let cases = [
        ("{ purge }", none.clone()),
        ("{ purge(id: 1) { token } }", none.clone()),
        ("{ purge(nope: 1) { nope } }", none.clone()),
        ("{ read purge(id: 1) { token } }", none.clone()),
        ("mutation { destroy { token } }", none.clone()),
        ("mutation { destroy again: destroy }", none.clone()),
        (
            "query($x: SecretInput) { read(value: $x) }",
            json!({"x": {}}),
        ),
        (
            "query($x: SecretInput) { read(value: $x) }",
            json!({"x": null}),
        ),
        (
            "query($x: SecretInput = {}) { read(value: $x) }",
            none.clone(),
        ),
        ("query($x: Secret!) { read(value: $x) }", json!({"x": "y"})),
    ];
    for (document, variables) in cases {
        let with = run(admin_catalog(), document, &variables).await;
        let without = run(reader_catalog(), document, &variables).await;
        assert_eq!(with, without, "{document} {variables}");
    }
}

#[tokio::test]
async fn unauthorized_operation_reads_as_an_unknown_field() {
    let denied = run(admin_catalog(), "{ purge(id: 1) { token } }", &json!({})).await;
    let missing = run(admin_catalog(), "{ vanish(id: 1) { token } }", &json!({})).await;
    for (envelope, name) in [(denied, "purge"), (missing, "vanish")] {
        assert_eq!(envelope.exit_code, 2);
        assert_eq!(envelope.data, None);
        assert_eq!(envelope.errors.len(), 1);
        assert_eq!(envelope.errors[0].code.as_deref(), Some("UNKNOWN_FIELD"));
        assert_eq!(
            envelope.errors[0].message,
            format!("unknown field '{name}'")
        );
        assert!(envelope.errors[0].path.is_empty());
    }
    assert!(!runtime(admin_catalog()).printed_schema().contains("purge"));
}

#[test]
fn authorized_operations_must_exist_in_the_full_catalog() {
    let mut resolvers = ResolverMap::new();
    resolvers.insert((OperationKind::Query, "read".into()), Arc::new(Echo));
    let mut empty = reader_catalog();
    empty.operations.clear();
    assert!(matches!(
        Runtime::new(empty, reader_catalog(), resolvers),
        Err(KitError::InvalidCatalog(_))
    ));
}
