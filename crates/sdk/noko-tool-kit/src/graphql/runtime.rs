//! Tier-isolated, bounded execution of validated GraphQL operations.

use super::{
    GraphqlError, LIMIT_CONCURRENT_QUERY_RESOLVERS,
    ast::{Field, GqlValue},
    coerce, parser, projection, validator,
};
use crate::{
    catalog::{Catalog, OperationKind},
    envelope::{Diagnostics, Envelope, EnvelopeError},
    error::KitError,
};
use serde_json::{Map, Value};
use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc};
use tokio::{sync::Semaphore, task::JoinSet};

/// Error returned by a resolver. Private messages are never exposed to callers.
#[derive(Debug, Clone)]
pub struct ResolverError {
    pub message: String,
    pub published: bool,
}
/// Boxed asynchronous resolver output.
pub type ResolverFuture<'a> =
    Pin<Box<dyn Future<Output = Result<Value, ResolverError>> + Send + 'a>>;
/// A resolver for a single catalog operation.
pub trait Resolver: Send + Sync {
    fn resolve(&self, arguments: Map<String, Value>) -> ResolverFuture<'_>;
}
/// Resolvers are keyed by operation kind and name, never by name alone.
pub type ResolverMap = BTreeMap<(OperationKind, String), Arc<dyn Resolver>>;

/// Executes documents against one tier's catalog. Operations and types outside that
/// catalog do not exist here, so callers cannot learn their names from any response.
pub struct Runtime {
    authorized_catalog: Catalog,
    resolvers: ResolverMap,
}

fn error(code: &str, message: impl Into<String>, path: Vec<String>) -> EnvelopeError {
    EnvelopeError {
        message: message.into(),
        code: Some(code.to_owned()),
        path,
        diagnostics: Diagnostics::default(),
    }
}
fn result(data: Option<Value>, errors: Vec<EnvelopeError>, exit_code: i32) -> Envelope {
    Envelope {
        data,
        errors,
        request_id: None,
        exit_code,
        raw_output: String::new(),
    }
}
fn invalid(err: GraphqlError) -> Envelope {
    result(None, vec![error(err.code, err.message, Vec::new())], 2)
}

impl Runtime {
    /// Build a runtime requiring only resolvers available to this tier.
    ///
    /// `full_catalog` is consulted only here, to check that the authorized operations are a
    /// subset of it. The authorized catalog must define every type its operations use.
    ///
    /// # Errors
    /// [`KitError::InvalidCatalog`] for an authorized operation that is missing from the
    /// full catalog or has no resolver.
    pub fn new(
        full_catalog: Catalog,
        authorized_catalog: Catalog,
        resolvers: ResolverMap,
    ) -> Result<Self, KitError> {
        for operation in &authorized_catalog.operations {
            if full_catalog
                .operation(operation.kind, &operation.name)
                .is_none()
            {
                return Err(KitError::InvalidCatalog(format!(
                    "authorized operation '{}' is not in the full catalog",
                    operation.name
                )));
            }
            if operation.kind != OperationKind::Command
                && !resolvers.contains_key(&(operation.kind, operation.name.clone()))
            {
                return Err(KitError::InvalidCatalog(format!(
                    "missing resolver for '{}'",
                    operation.name
                )));
            }
        }
        Ok(Self {
            authorized_catalog,
            resolvers,
        })
    }
    /// Expose only the authorized catalog's schema.
    #[must_use]
    pub fn printed_schema(&self) -> String {
        self.authorized_catalog.sdl()
    }

    /// Parse, validate and execute a query or mutation.
    pub async fn execute(&self, document: &str, variables: &Map<String, Value>) -> Envelope {
        let document = match parser::parse(document) {
            Ok(document) => document,
            Err(err) => return invalid(err),
        };
        if let Err(err) = validator::validate(&document, variables, &self.authorized_catalog) {
            return invalid(err);
        }

        let mut vars = variables.clone();
        for def in &document.variables {
            if !vars.contains_key(&def.name)
                && let Some(default) = &def.default_value
            {
                match coerce::value_to_json(default, &vars) {
                    Ok(value) => {
                        vars.insert(def.name.clone(), value);
                    }
                    Err(err) => return invalid(err),
                }
            }
            if let Some(value) = vars.remove(&def.name) {
                match coerce::materialize(value, &def.ty, &self.authorized_catalog) {
                    Ok(value) => {
                        vars.insert(def.name.clone(), value);
                    }
                    Err(err) => return invalid(err),
                }
            }
        }
        let mut jobs = Vec::new();
        for field in document.fields {
            let Some(operation) = self
                .authorized_catalog
                .operation(document.kind, &field.name)
            else {
                return invalid(GraphqlError::new("UNKNOWN_FIELD", "unknown operation"));
            };
            let mut arguments = Map::new();
            for (name, value) in &field.arguments {
                if matches!(value, GqlValue::Variable(name) if !vars.contains_key(name)) {
                    continue;
                }
                match coerce::value_to_json(value, &vars) {
                    Ok(value) => {
                        arguments.insert(name.clone(), value);
                    }
                    Err(err) => return invalid(err),
                }
            }
            let mut seen = std::collections::BTreeSet::new();
            for arg in &operation.args {
                if !seen.insert(&arg.name) {
                    continue;
                }
                let value = arguments
                    .remove(&arg.name)
                    .or_else(|| arg.default_value.clone());
                if let Some(value) = value {
                    match coerce::materialize(value, &arg.ty, &self.authorized_catalog) {
                        Ok(value) => {
                            arguments.insert(arg.name.clone(), value);
                        }
                        Err(err) => return invalid(err),
                    }
                }
            }
            let Some(resolver) = self.resolvers.get(&(document.kind, field.name.clone())) else {
                return invalid(GraphqlError::new("UNKNOWN_FIELD", "missing resolver"));
            };
            jobs.push((field, Arc::clone(resolver), arguments));
        }
        let mut results = Vec::with_capacity(jobs.len());
        if document.kind == OperationKind::Mutation {
            for (field, resolver, arguments) in jobs {
                results.push(run_field(field, resolver, arguments).await);
            }
        } else {
            let semaphore = Arc::new(Semaphore::new(LIMIT_CONCURRENT_QUERY_RESOLVERS));
            let mut tasks = JoinSet::new();
            for (index, (field, resolver, arguments)) in jobs.into_iter().enumerate() {
                let semaphore = Arc::clone(&semaphore);
                tasks.spawn(async move {
                    let permit = semaphore.acquire_owned().await;
                    let output = match permit {
                        Ok(_permit) => run_field(field, resolver, arguments).await,
                        Err(_) => (
                            String::new(),
                            Value::Null,
                            Some(error("RESOLVER_ERROR", "resolver failed", Vec::new())),
                        ),
                    };
                    (index, output)
                });
            }
            let mut ordered = BTreeMap::new();
            while let Some(completed) = tasks.join_next().await {
                match completed {
                    Ok((index, output)) => {
                        ordered.insert(index, output);
                    }
                    Err(_) => {
                        return result(
                            None,
                            vec![error("RESOLVER_ERROR", "resolver failed", Vec::new())],
                            1,
                        );
                    }
                }
            }
            results.extend(ordered.into_values());
        }
        let mut data = Map::new();
        let mut errors = Vec::new();
        for (key, value, err) in results {
            data.insert(key, value);
            if let Some(err) = err {
                errors.push(err);
            }
        }
        let exit_code = i32::from(!errors.is_empty());
        result(Some(Value::Object(data)), errors, exit_code)
    }
}

async fn run_field(
    field: Field,
    resolver: Arc<dyn Resolver>,
    arguments: Map<String, Value>,
) -> (String, Value, Option<EnvelopeError>) {
    let key = field.response_key().to_owned();
    let path = vec![key.clone()];
    let value = match resolver.resolve(arguments).await {
        Ok(value) => value,
        Err(err) => {
            return (
                key,
                Value::Null,
                Some(error(
                    "RESOLVER_ERROR",
                    if err.published {
                        err.message
                    } else {
                        "resolver failed".to_owned()
                    },
                    path,
                )),
            );
        }
    };
    match projection::check_result(&value)
        .and_then(|()| projection::project(&value, &field.selection))
    {
        Ok(value) => (key, value, None),
        Err(message) => (
            key,
            Value::Null,
            Some(error("RESOLVER_SHAPE", message, path)),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::{Operation, TypeRef};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Counter(Arc<AtomicUsize>);
    impl Resolver for Counter {
        fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { Ok(Value::String("ok".into())) })
        }
    }
    fn op(kind: OperationKind) -> Operation {
        Operation {
            name: "foo".into(),
            kind,
            description: None,
            args: vec![],
            result_type: Some(TypeRef::Named("String".into())),
        }
    }
    fn catalog(operations: Vec<Operation>) -> Catalog {
        Catalog {
            provider: "test".into(),
            tier: "reader".into(),
            operations,
            types: vec![],
        }
    }
    #[tokio::test]
    async fn same_name_other_kind_is_unknown_and_runs_no_resolver() {
        let counter = Arc::new(AtomicUsize::new(0));
        let mut resolvers: ResolverMap = BTreeMap::new();
        resolvers.insert(
            (OperationKind::Query, "foo".into()),
            Arc::new(Counter(counter.clone())),
        );
        let runtime = Runtime::new(
            catalog(vec![op(OperationKind::Query), op(OperationKind::Mutation)]),
            catalog(vec![op(OperationKind::Query)]),
            resolvers,
        )
        .expect("authorized resolver exists");
        let result = runtime.execute("mutation { foo }", &Map::new()).await;
        assert_eq!(result.exit_code, 2);
        assert_eq!(result.data, None);
        assert_eq!(result.errors[0].code.as_deref(), Some("UNKNOWN_FIELD"));
        assert_eq!(counter.load(Ordering::SeqCst), 0);
    }
    struct Hidden;
    impl Resolver for Hidden {
        fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async { Ok(serde_json::json!({"selected": 1, "hidden": vec![0; 1001]})) })
        }
    }
    struct PrivateError;
    impl Resolver for PrivateError {
        fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async {
                Err(ResolverError {
                    message: "private details".into(),
                    published: false,
                })
            })
        }
    }
    #[tokio::test]
    async fn private_errors_are_masked_with_partial_data() {
        let mut resolvers: ResolverMap = BTreeMap::new();
        resolvers.insert((OperationKind::Query, "foo".into()), Arc::new(PrivateError));
        let runtime = Runtime::new(
            catalog(vec![op(OperationKind::Query)]),
            catalog(vec![op(OperationKind::Query)]),
            resolvers,
        )
        .expect("resolver exists");
        let output = runtime.execute("{ foo }", &Map::new()).await;
        assert_eq!(output.exit_code, 1);
        assert_eq!(output.data, Some(serde_json::json!({"foo":null})));
        assert_eq!(output.errors[0].message, "resolver failed");
    }
    #[tokio::test]
    async fn full_hidden_result_is_budgeted_before_projection() {
        let mut operation = op(OperationKind::Query);
        operation.result_type = Some(TypeRef::Named("Item".into()));
        let mut schema = catalog(vec![operation]);
        schema.types.push(crate::catalog::NamedType {
            name: "Item".into(),
            description: None,
            kind: crate::catalog::NamedTypeKind::Object {
                fields: vec![crate::catalog::FieldDef {
                    name: "selected".into(),
                    description: None,
                    ty: TypeRef::Named("Int".into()),
                    args: vec![],
                }],
            },
        });
        let mut resolvers: ResolverMap = BTreeMap::new();
        resolvers.insert((OperationKind::Query, "foo".into()), Arc::new(Hidden));
        let runtime = Runtime::new(schema.clone(), schema, resolvers).expect("resolver exists");
        let output = runtime.execute("{ foo { selected } }", &Map::new()).await;
        assert_eq!(output.exit_code, 1);
        assert_eq!(output.errors[0].code.as_deref(), Some("RESOLVER_SHAPE"));
        assert_eq!(output.data, Some(serde_json::json!({"foo":null})));
    }
    struct Concurrent {
        active: Arc<AtomicUsize>,
        max: Arc<AtomicUsize>,
    }
    impl Resolver for Concurrent {
        fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
            Box::pin(async move {
                let active = self.active.fetch_add(1, Ordering::SeqCst) + 1;
                self.max.fetch_max(active, Ordering::SeqCst);
                for _ in 0..16 {
                    tokio::task::yield_now().await;
                }
                self.active.fetch_sub(1, Ordering::SeqCst);
                Ok(Value::String("ok".into()))
            })
        }
    }
    #[tokio::test]
    async fn concurrent_queries_are_bounded() {
        let active = Arc::new(AtomicUsize::new(0));
        let max = Arc::new(AtomicUsize::new(0));
        let mut resolvers: ResolverMap = BTreeMap::new();
        resolvers.insert(
            (OperationKind::Query, "foo".into()),
            Arc::new(Concurrent {
                active,
                max: max.clone(),
            }),
        );
        let schema = catalog(vec![op(OperationKind::Query)]);
        let runtime = Runtime::new(schema.clone(), schema, resolvers).expect("resolver exists");
        let query = format!(
            "{{ {} }}",
            (0..12)
                .map(|n| format!("f{n}: foo"))
                .collect::<Vec<_>>()
                .join(" ")
        );
        let output = runtime.execute(&query, &Map::new()).await;
        assert_eq!(output.exit_code, 0);
        assert_eq!(
            output
                .data
                .and_then(|data| data.as_object().map(|object| object.len())),
            Some(12)
        );
        assert_eq!(max.load(Ordering::SeqCst), LIMIT_CONCURRENT_QUERY_RESOLVERS);
    }
}
