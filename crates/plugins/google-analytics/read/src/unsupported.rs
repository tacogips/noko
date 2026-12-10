//! Fail-closed placeholders for reader fields not yet mapped to a request.
use crate::unsupported_specs::UNSUPPORTED;
use noko_tool_kit::{
    catalog::{Catalog, Operation, OperationKind, TypeRef},
    graphql::{Resolver, ResolverFuture, ResolverMap, runtime::ResolverError},
};
use serde_json::{Map, Value};
use std::sync::Arc;

/// Expose the known field names while refusing unmapped requests.
pub fn add_unsupported_catalog(catalog: &mut Catalog) {
    for field in UNSUPPORTED {
        catalog.operations.push(Operation {
            name: (*field).into(),
            kind: OperationKind::Query,
            description: Some("This operation is not yet supported.".into()),
            args: vec![],
            result_type: Some(TypeRef::Named("JSON".into())),
        });
    }
}
struct Unsupported;
impl Resolver for Unsupported {
    fn resolve(&self, _args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async {
            Err(ResolverError {
                message: "unsupported operation".into(),
                published: true,
            })
        })
    }
}
/// Register locally rejecting resolvers for unmapped fields.
pub fn register_unsupported_resolvers(resolvers: &mut ResolverMap) {
    for field in UNSUPPORTED {
        resolvers.insert(
            (OperationKind::Query, (*field).into()),
            Arc::new(Unsupported),
        );
    }
}
