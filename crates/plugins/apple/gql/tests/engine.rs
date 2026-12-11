use noko_plugin_apple_core::{AppleError, AppleRole, ErrorCode};
use noko_plugin_apple_gql::{
    FieldShape, GqlLimits, NamedInputType, OperationKind, ResolverRegistry, SchemaView, TypeRef,
    coerce_variables, execute, parse_document,
};
use serde_json::{Map, Value, json};
use std::{cell::RefCell, collections::BTreeMap};

struct Schema;
impl SchemaView for Schema {
    fn root_field(&self, _: OperationKind, name: &str) -> Option<FieldShape> {
        match name {
            "first" | "second" | "write" => Some(FieldShape {
                arguments: BTreeMap::from([("n".into(), TypeRef::Named("Int".into()))]),
                fields: BTreeMap::from([("name".into(), FieldShape::default())]),
            }),
            _ => None,
        }
    }
}
#[derive(Default)]
struct Registry(RefCell<Vec<String>>);
impl ResolverRegistry for Registry {
    fn contains(&self, _: OperationKind, _: &str) -> bool {
        true
    }
    fn resolve(
        &self,
        _: OperationKind,
        field: &str,
        _: Map<String, Value>,
    ) -> Result<Value, AppleError> {
        self.0.borrow_mut().push(field.into());
        Ok(json!({"name":field}))
    }
}
#[test]
fn operations_and_unsupported_constructs() {
    let l = GqlLimits::default();
    for text in [
        "query Q($x:Int){ a:first(n:$x){ name } }",
        "mutation M($x:Int){ a:write(n:$x){ name } }",
    ] {
        assert!(parse_document(text, &l).is_ok());
    }
    for text in [
        "query { first { ...F } } fragment F on T { name }",
        "query { first { ...F } }",
        "query { first { ... on T { name } } }",
        "subscription S { first { name } }",
        "query A { first { name } } query B { second { name } }",
    ] {
        assert_eq!(
            parse_document(text, &l).unwrap_err().code(),
            ErrorCode::GraphqlValidationError
        );
    }
}
#[test]
fn coercion_is_strict() {
    let doc = parse_document(
        "query($i:Int!, $f:Float, $b:Boolean, $s:String, $l:[Int!], $o:Input) { first { name } }",
        &GqlLimits::default(),
    )
    .unwrap();
    let raw = json!({"i":1,"f":1.0,"b":true,"s":"x","l":[1,2],"o":{"x":1}})
        .as_object()
        .unwrap()
        .clone();
    assert_eq!(coerce_variables(&doc.variables, &raw).unwrap(), raw);
    for (key, value) in [
        ("i", json!(1.0)),
        ("i", json!(true)),
        ("i", Value::Null),
        ("f", json!("1")),
        ("b", json!(1)),
        ("s", json!(1)),
        ("l", json!([1, null])),
    ] {
        let mut bad = raw.clone();
        bad.insert(key.into(), value);
        assert_eq!(
            coerce_variables(&doc.variables, &bad).unwrap_err().code(),
            ErrorCode::GraphqlValidationError
        );
    }
    let mut bad = raw.clone();
    bad.insert("i".into(), json!(true));
    match coerce_variables(&doc.variables, &bad).unwrap_err() {
        AppleError::Coded { details, .. } => {
            assert_eq!(details.get("variable").map(String::as_str), Some("i"))
        }
        other => panic!("unexpected error: {other:?}"),
    }
    let mut nullable = raw;
    nullable.insert("s".into(), Value::Null);
    assert!(coerce_variables(&doc.variables, &nullable).is_ok());
}
#[test]
fn authorization_and_serial_projection() {
    let registry = Registry::default();
    let mutation = "mutation($x:Int!){ result:write(n:$x){ label:name } }";
    let vars = json!({"x":1}).as_object().unwrap().clone();
    let response = execute(AppleRole::Reader, mutation, &vars, &Schema, &registry);
    assert_eq!(response.errors[0].code(), ErrorCode::WriteDisabledInReader);
    assert!(registry.0.borrow().is_empty());
    let response = execute(AppleRole::Full, mutation, &vars, &Schema, &registry);
    assert_eq!(response.data, Some(json!({"result":{"label":"write"}})));
    let response = execute(
        AppleRole::Reader,
        "{ a:first { label:name } b:second { name } }",
        &Map::new(),
        &Schema,
        &registry,
    );
    assert_eq!(
        response.data,
        Some(json!({"a":{"label":"first"},"b":{"name":"second"}}))
    );
    assert_eq!(*registry.0.borrow(), vec!["write", "first", "second"]);
}
#[test]
fn limits_are_enforced() {
    assert_eq!(
        parse_document(&" ".repeat(65537), &GqlLimits::default())
            .unwrap_err()
            .code(),
        ErrorCode::GraphqlSyntaxError
    );
    let nested = format!("{}name{}", "{a ".repeat(17), "}".repeat(17));
    assert_eq!(
        parse_document(&nested, &GqlLimits::default())
            .unwrap_err()
            .code(),
        ErrorCode::GraphqlSyntaxError
    );
}
proptest::proptest! { #[test] fn arbitrary_input_does_not_panic(input in ".*") { let _ = parse_document(&input, &GqlLimits::default()); } }

#[test]
fn names_and_malformed_documents_are_classified() {
    let limits = GqlLimits::default();
    for query in [
        "{ fragment subscription }",
        "{ first(subscription: 1) { name } }",
    ] {
        assert!(parse_document(query, &limits).is_ok());
    }
    for query in ["{ ... }", "subscription {", "{ first { ... } }"] {
        assert_eq!(
            parse_document(query, &limits).unwrap_err().code(),
            ErrorCode::GraphqlSyntaxError
        );
    }
    for query in [
        "{ first { name } }\n\n{ second { name } }",
        "fragment F on T { name }",
    ] {
        assert_eq!(
            parse_document(query, &limits).unwrap_err().code(),
            ErrorCode::GraphqlValidationError
        );
    }
}

#[test]
fn schema_checks_recursive_input_objects() {
    struct InputSchema;
    impl SchemaView for InputSchema {
        fn root_field(&self, _: OperationKind, name: &str) -> Option<FieldShape> {
            (name == "first").then(|| FieldShape {
                arguments: BTreeMap::from([("input".into(), TypeRef::Named("Input".into()))]),
                fields: BTreeMap::from([("name".into(), FieldShape::default())]),
            })
        }
        fn input_fields(&self, name: &str) -> Option<BTreeMap<String, TypeRef>> {
            match name {
                "Input" => Some(BTreeMap::from([(
                    "items".into(),
                    TypeRef::List(Box::new(TypeRef::Named("Nested".into()))),
                )])),
                "Nested" => Some(BTreeMap::from([(
                    "count".into(),
                    TypeRef::NonNull(Box::new(TypeRef::Named("Int".into()))),
                )])),
                _ => None,
            }
        }
    }
    let registry = Registry::default();
    let source = "query($v: Input) { first(input: $v) { name } }";
    let good = json!({"v": {"items": [{"count": 1}]}})
        .as_object()
        .unwrap()
        .clone();
    assert!(
        execute(AppleRole::Full, source, &good, &InputSchema, &registry)
            .errors
            .is_empty()
    );
    let bad = json!({"v": {"items": [{"count": true}]}})
        .as_object()
        .unwrap()
        .clone();
    assert_eq!(
        execute(AppleRole::Full, source, &bad, &InputSchema, &registry).errors[0].code(),
        ErrorCode::GraphqlValidationError
    );
}

#[test]
fn schema_validates_enums_and_custom_scalars() {
    struct NamedSchema;
    impl SchemaView for NamedSchema {
        fn root_field(&self, _: OperationKind, name: &str) -> Option<FieldShape> {
            (name == "first").then(|| FieldShape {
                arguments: BTreeMap::from([
                    ("order".into(), TypeRef::Named("SortOrder".into())),
                    ("at".into(), TypeRef::Named("DateTime".into())),
                ]),
                fields: BTreeMap::from([("name".into(), FieldShape::default())]),
            })
        }
        fn named_input_type(&self, name: &str) -> Option<NamedInputType> {
            match name {
                "SortOrder" => Some(NamedInputType::Enum(vec!["ASC".into(), "DESC".into()])),
                "DateTime" => Some(NamedInputType::Scalar),
                _ => None,
            }
        }
    }
    let registry = Registry::default();
    let source =
        "query($order: SortOrder = ASC, $at: DateTime) { first(order: $order, at: $at) { name } }";
    let vars = json!({"order":"ASC", "at":"2026-01-01"})
        .as_object()
        .unwrap()
        .clone();
    assert!(
        execute(AppleRole::Full, source, &vars, &NamedSchema, &registry)
            .errors
            .is_empty()
    );
    assert!(
        execute(
            AppleRole::Full,
            "{ first(order: ASC) { name } }",
            &Map::new(),
            &NamedSchema,
            &registry
        )
        .errors
        .is_empty()
    );
    let invalid = json!({"order":"SIDEWAYS"}).as_object().unwrap().clone();
    assert_eq!(
        execute(AppleRole::Full, source, &invalid, &NamedSchema, &registry).errors[0].code(),
        ErrorCode::GraphqlValidationError
    );
    assert_eq!(
        execute(
            AppleRole::Full,
            "{ first(order: SIDEWAYS) { name } }",
            &Map::new(),
            &NamedSchema,
            &registry
        )
        .errors[0]
            .code(),
        ErrorCode::GraphqlValidationError
    );
}

#[test]
fn accepted_limits_and_conflicting_selections() {
    let limits = GqlLimits::default();
    let nested = format!("{}name{}", "{a ".repeat(16), "}".repeat(16));
    assert!(parse_document(&nested, &limits).is_ok());
    let exact = format!(
        "{{ first {{ name }} }}{}",
        " ".repeat(65536 - "{ first { name } }".len())
    );
    assert_eq!(exact.len(), 65536);
    assert!(parse_document(&exact, &limits).is_ok());
    for source in [
        "{ a:first { name } a:second { name } }",
        "{ first { name(extra: 1) } }",
    ] {
        assert_eq!(
            execute(
                AppleRole::Full,
                source,
                &Map::new(),
                &Schema,
                &Registry::default()
            )
            .errors[0]
                .code(),
            ErrorCode::GraphqlValidationError
        );
    }
}

#[test]
fn resolver_failure_preserves_other_fields() {
    struct Failing;
    impl ResolverRegistry for Failing {
        fn contains(&self, _: OperationKind, _: &str) -> bool {
            true
        }
        fn resolve(
            &self,
            _: OperationKind,
            field: &str,
            _: Map<String, Value>,
        ) -> Result<Value, AppleError> {
            if field == "first" {
                Err(AppleError::coded(
                    ErrorCode::GraphqlValidationError,
                    "failure",
                ))
            } else {
                Ok(json!({"name": field}))
            }
        }
    }
    let response = execute(
        AppleRole::Full,
        "{ first { name } second { name } }",
        &Map::new(),
        &Schema,
        &Failing,
    );
    assert_eq!(
        response.data,
        Some(json!({"first": null, "second": {"name":"second"}}))
    );
    assert_eq!(response.errors.len(), 1);
}

#[test]
fn omitted_variables_omit_optional_arguments_and_reject_required_ones() {
    struct ArgumentSchema(bool);
    impl SchemaView for ArgumentSchema {
        fn root_field(&self, _: OperationKind, name: &str) -> Option<FieldShape> {
            (name == "first").then(|| FieldShape {
                arguments: BTreeMap::from([(
                    "n".into(),
                    if self.0 {
                        TypeRef::NonNull(Box::new(TypeRef::Named("Int".into())))
                    } else {
                        TypeRef::Named("Int".into())
                    },
                )]),
                fields: BTreeMap::from([("name".into(), FieldShape::default())]),
            })
        }
    }
    #[derive(Default)]
    struct Capturing(RefCell<Vec<Map<String, Value>>>);
    impl ResolverRegistry for Capturing {
        fn contains(&self, _: OperationKind, _: &str) -> bool {
            true
        }
        fn resolve(
            &self,
            _: OperationKind,
            _: &str,
            args: Map<String, Value>,
        ) -> Result<Value, AppleError> {
            self.0.borrow_mut().push(args);
            Ok(json!({"name":"first"}))
        }
    }
    let registry = Capturing::default();
    let query = "query($x: Int) { first(n: $x) { name } }";
    let response = execute(
        AppleRole::Full,
        query,
        &Map::new(),
        &ArgumentSchema(false),
        &registry,
    );
    assert!(response.errors.is_empty());
    assert_eq!(registry.0.borrow().as_slice(), &[Map::new()]);
    let response = execute(
        AppleRole::Full,
        query,
        &Map::new(),
        &ArgumentSchema(true),
        &registry,
    );
    assert_eq!(response.errors[0].code(), ErrorCode::GraphqlValidationError);
    assert_eq!(registry.0.borrow().len(), 1);
}

#[test]
fn unknown_fields_are_rejected() {
    for source in ["{ unknown { name } }", "{ first { unknown } }"] {
        let response = execute(
            AppleRole::Full,
            source,
            &Map::new(),
            &Schema,
            &Registry::default(),
        );
        assert_eq!(response.errors[0].code(), ErrorCode::GraphqlValidationError);
    }
}
