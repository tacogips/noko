use noko_tool_kit::catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef};
use noko_tool_kit::error::ResourceLimitKind;
use noko_tool_kit::graphql::{
    LIMIT_CONTAINER_ENTRIES, LIMIT_DEPTH, LIMIT_DOCUMENT_BYTES, LIMIT_INPUT_VALUE_NODES,
    LIMIT_RESOLVER_RESULT_NODES, LIMIT_ROOT_FIELDS, LIMIT_SELECTIONS, LIMIT_TOKENS, lexer::lex,
    parser::parse, projection::check_result, validator::validate,
};
use serde_json::{Map, Value, json};

#[test]
fn document_bytes_exact_limit_and_one_over() {
    let valid = format!("{{ a }}{}", " ".repeat(LIMIT_DOCUMENT_BYTES - 5));
    assert_eq!(valid.len(), LIMIT_DOCUMENT_BYTES);
    assert!(parse(&valid).is_ok());
    let error = parse(&(valid + " ")).expect_err("document over limit");
    assert_eq!(error.code, "SYNTAX");
}

#[test]
fn token_count_includes_comments_at_exact_limit() {
    let comments = "# c\n".repeat(LIMIT_TOKENS - 3);
    assert!(lex(&(comments.clone() + "{ a }")).is_ok());
    assert_eq!(
        lex(&(comments + "# c\n{ a }"))
            .expect_err("one token over")
            .code,
        "SYNTAX"
    );
}

#[test]
fn depth_exact_limit_and_one_over() {
    fn nested(n: usize) -> String {
        format!("{}{}", "{ a ".repeat(n), " }".repeat(n))
    }
    assert!(parse(&nested(LIMIT_DEPTH)).is_ok());
    assert_eq!(
        parse(&nested(LIMIT_DEPTH + 1))
            .expect_err("depth over limit")
            .code,
        "SYNTAX"
    );
}

#[test]
fn selection_count_exact_limit_and_one_over() {
    fn document(n: usize) -> String {
        format!("{{ root {{ {} }} }}", "a ".repeat(n - 1))
    }
    assert!(parse(&document(LIMIT_SELECTIONS)).is_ok());
    assert_eq!(
        parse(&document(LIMIT_SELECTIONS + 1))
            .expect_err("selections over limit")
            .code,
        "SYNTAX"
    );
}

#[test]
fn root_field_count_exact_limit_and_one_over() {
    fn document(n: usize) -> String {
        format!("{{ {} }}", "a ".repeat(n))
    }
    assert!(parse(&document(LIMIT_ROOT_FIELDS)).is_ok());
    assert_eq!(
        parse(&document(LIMIT_ROOT_FIELDS + 1))
            .expect_err("roots over limit")
            .code,
        "SYNTAX"
    );
}

#[test]
fn container_width_exact_limit_and_one_over() {
    fn document(n: usize) -> String {
        format!("{{ a(v: [{}]) }}", "0 ".repeat(n))
    }
    assert!(parse(&document(LIMIT_CONTAINER_ENTRIES)).is_ok());
    assert_eq!(
        parse(&document(LIMIT_CONTAINER_ENTRIES + 1))
            .expect_err("container over limit")
            .code,
        "SYNTAX"
    );
    assert!(check_result(&json!(vec![0; LIMIT_CONTAINER_ENTRIES])).is_ok());
    assert!(check_result(&json!(vec![0; LIMIT_CONTAINER_ENTRIES + 1])).is_err());
}

fn tree(last: usize) -> Value {
    let mut chunks = vec![json!(vec![0; 1000]); 9];
    chunks.push(json!(vec![0; last]));
    Value::Array(chunks)
}

fn schema() -> Catalog {
    Catalog {
        provider: "test".into(),
        tier: "test".into(),
        types: vec![],
        operations: vec![Operation {
            name: "a".into(),
            kind: OperationKind::Query,
            description: None,
            args: vec![ArgDef {
                name: "v".into(),
                description: None,
                ty: TypeRef::Named("JSON".into()),
                default_value: None,
            }],
            result_type: Some(TypeRef::Named("String".into())),
        }],
    }
}

#[test]
fn cumulative_input_nodes_exact_limit_and_one_over() {
    assert_eq!(LIMIT_INPUT_VALUE_NODES, 10_000);
    let document = parse("query($v: JSON) { a(v: $v) }").expect("syntax");
    let mut vars = Map::new();
    vars.insert("v".into(), tree(989));
    assert!(validate(&document, &vars, &schema()).is_ok());
    vars.insert("v".into(), tree(990));
    let error = validate(&document, &vars, &schema()).expect_err("input budget exceeded");
    assert_eq!(error.limit, Some(ResourceLimitKind::InputValueNodes));
    assert!(error.message.contains(&LIMIT_INPUT_VALUE_NODES.to_string()));
}

#[test]
fn resolver_result_nodes_exact_limit_and_one_over() {
    assert_eq!(LIMIT_RESOLVER_RESULT_NODES, 10_000);
    assert!(check_result(&tree(989)).is_ok());
    assert!(check_result(&tree(990)).is_err());
}

#[tokio::test]
async fn query_concurrency_eight_and_nine_fields() {
    use noko_tool_kit::graphql::{
        LIMIT_CONCURRENT_QUERY_RESOLVERS,
        runtime::{Resolver, ResolverFuture, ResolverMap, Runtime},
    };
    use std::{
        collections::BTreeMap,
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
    };
    struct Count {
        current: Arc<AtomicUsize>,
        max: Arc<AtomicUsize>,
    }
    impl Resolver for Count {
        fn resolve(&self, _: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async move {
                let now = self.current.fetch_add(1, Ordering::SeqCst) + 1;
                self.max.fetch_max(now, Ordering::SeqCst);
                for _ in 0..16 {
                    tokio::task::yield_now().await;
                }
                self.current.fetch_sub(1, Ordering::SeqCst);
                Ok(json!("ok"))
            })
        }
    }
    for count in [
        LIMIT_CONCURRENT_QUERY_RESOLVERS,
        LIMIT_CONCURRENT_QUERY_RESOLVERS + 1,
    ] {
        let max = Arc::new(AtomicUsize::new(0));
        let resolver = Count {
            current: Arc::new(AtomicUsize::new(0)),
            max: max.clone(),
        };
        let mut resolvers: ResolverMap = BTreeMap::new();
        resolvers.insert((OperationKind::Query, "a".into()), Arc::new(resolver));
        let schema = schema();
        let runtime = Runtime::new(schema.clone(), schema, resolvers).expect("resolver exists");
        let fields = (0..count)
            .map(|i| format!("f{i}: a"))
            .collect::<Vec<_>>()
            .join(" ");
        let result = runtime
            .execute(&format!("{{ {fields} }}"), &Map::new())
            .await;
        assert_eq!(result.exit_code, 0);
        assert_eq!(
            result
                .data
                .and_then(|data| data.as_object().map(|object| object.len())),
            Some(count)
        );
        assert_eq!(max.load(Ordering::SeqCst), LIMIT_CONCURRENT_QUERY_RESOLVERS);
    }
}
