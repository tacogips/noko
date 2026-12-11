use super::*;

struct FixtureResolver {
    fail: bool,
}
impl noko_tool_kit::graphql::Resolver for FixtureResolver {
    fn resolve(
        &self,
        _args: serde_json::Map<String, Value>,
    ) -> noko_tool_kit::graphql::ResolverFuture<'_> {
        Box::pin(async move {
            if self.fail {
                Err(noko_tool_kit::graphql::runtime::ResolverError {
                    message: "fixture".into(),
                    published: true,
                })
            } else {
                Ok(json!("data"))
            }
        })
    }
}
fn execute_fixture(args: &Value) -> Result<noko_tool_kit::envelope::Envelope, AdapterError> {
    crate::canon::exact_keys(args, &["x"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let x = &args["x"];
    crate::canon::exact_keys(x, &["kind", "fields"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    crate::canon::exact_keys(&x["fields"], &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let class = x["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    if !["invalid", "denied", "fieldErrors", "clean"].contains(&class) {
        return Err(AdapterError::Decode("kind".into()));
    }
    let operation = Operation {
        name: "field".into(),
        kind: OperationKind::Query,
        description: None,
        args: vec![],
        result_type: Some(TypeRef::Named("String".into())),
    };
    let full = Catalog {
        provider: "fixture".into(),
        tier: "full".into(),
        operations: vec![operation],
        types: vec![],
    };
    let mut authorized = full.clone();
    if class == "denied" {
        authorized.operations.clear();
    }
    let mut resolvers = noko_tool_kit::graphql::ResolverMap::new();
    resolvers.insert(
        (OperationKind::Query, "field".into()),
        std::sync::Arc::new(FixtureResolver {
            fail: class == "fieldErrors",
        }),
    );
    let runtime = noko_tool_kit::graphql::Runtime::new(full, authorized, resolvers)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let executor = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let query = if class == "invalid" { "{" } else { "{ field }" };
    Ok(executor.block_on(runtime.execute(query, &serde_json::Map::new())))
}
pub(super) fn runtime_exit(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(execute_fixture(args)?.exit_code.to_string()))
}
pub(super) fn runtime_data(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(execute_fixture(args)?.data.is_some()))
}
pub(super) fn data_presence(_args: &Value, actual: &Value, expected: &Value) -> bool {
    actual.as_bool() == Some(!expected.is_null())
}
struct CountingResolver {
    value: usize,
    current: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    peak: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}
impl noko_tool_kit::graphql::Resolver for CountingResolver {
    fn resolve(
        &self,
        _args: serde_json::Map<String, Value>,
    ) -> noko_tool_kit::graphql::ResolverFuture<'_> {
        Box::pin(async move {
            use std::sync::atomic::Ordering;
            let now = self.current.fetch_add(1, Ordering::SeqCst) + 1;
            self.peak.fetch_max(now, Ordering::SeqCst);
            tokio::task::yield_now().await;
            self.current.fetch_sub(1, Ordering::SeqCst);
            Ok(json!(self.value))
        })
    }
}
fn execute_roots(
    roots: &[String],
) -> Result<(noko_tool_kit::envelope::Envelope, usize), AdapterError> {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let current = Arc::new(AtomicUsize::new(0));
    let peak = Arc::new(AtomicUsize::new(0));
    let mut operations = Vec::new();
    let mut resolvers = noko_tool_kit::graphql::ResolverMap::new();
    for name in roots {
        if name.is_empty()
            || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
            || !name.as_bytes()[0].is_ascii_alphabetic()
            || resolvers.contains_key(&(OperationKind::Query, name.clone()))
        {
            return Err(AdapterError::Domain(
                "root names must be distinct GraphQL names".into(),
            ));
        }
        operations.push(Operation {
            name: name.clone(),
            kind: OperationKind::Query,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("Int".into())),
        });
        resolvers.insert(
            (OperationKind::Query, name.clone()),
            Arc::new(CountingResolver {
                value: name.len(),
                current: current.clone(),
                peak: peak.clone(),
            }) as Arc<dyn noko_tool_kit::graphql::Resolver>,
        );
    }
    let catalog = Catalog {
        provider: "fixture".into(),
        tier: "full".into(),
        operations,
        types: vec![],
    };
    let runtime = noko_tool_kit::graphql::Runtime::new(catalog.clone(), catalog, resolvers)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let executor = tokio::runtime::Builder::new_current_thread()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let query = format!("{{ {} }}", roots.join(" "));
    let result = executor.block_on(runtime.execute(&query, &serde_json::Map::new()));
    if result.exit_code != 0 {
        return Err(AdapterError::Rust(format!(
            "runtime exit {}",
            result.exit_code
        )));
    }
    Ok((result, peak.load(Ordering::SeqCst)))
}
pub(super) fn active_resolvers(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["n"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let n =
        crate::canon::decode_u64(&args["n"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if !(1..=64).contains(&n) {
        return Err(AdapterError::Domain(
            "root count must be between 1 and 64".into(),
        ));
    }
    let roots: Vec<_> = (0..n).map(|i| format!("f{i}")).collect();
    Ok(json!(execute_roots(&roots)?.1.to_string()))
}
pub(super) fn ordered_results(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["roots"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let roots: Vec<String> = args["roots"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("roots".into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("root".into()))
        })
        .collect::<Result<_, _>>()?;
    if roots.len() > 64 {
        return Err(AdapterError::Domain("root count must be at most 64".into()));
    }
    if roots.is_empty() {
        execute_roots(&["sentinel".into()])?;
        return Ok(json!([]));
    }
    let (result, _) = execute_roots(&roots)?;
    let data = result
        .data
        .ok_or_else(|| AdapterError::Rust("missing data".into()))?;
    Ok(Value::Array(
        roots.iter().map(|root| data[root].clone()).collect(),
    ))
}
pub(super) fn runtime_number(_args: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
