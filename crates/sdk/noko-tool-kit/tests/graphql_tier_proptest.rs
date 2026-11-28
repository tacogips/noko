use noko_tool_kit::{
    catalog::{Catalog, Operation, OperationKind, TypeRef},
    graphql::runtime::{Resolver, ResolverFuture, ResolverMap, Runtime},
};
use proptest::prelude::*;
use serde_json::{Map, Value};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

struct CountingResolver(Arc<AtomicUsize>);
impl Resolver for CountingResolver {
    fn resolve(&self, _arguments: Map<String, Value>) -> ResolverFuture<'_> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { Ok(Value::String("ok".into())) })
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
proptest! {
    #[test]
    fn unauthorized_selected_root_prevents_all_execution(
        access in proptest::collection::vec(any::<bool>(), 1..16),
        selection in proptest::collection::vec(0usize..64, 1..16),
    ) {
        let count = Arc::new(AtomicUsize::new(0));
        let selected: Vec<_> = selection.iter().map(|n| n % access.len()).collect();
        let denied = selected[0];
        let operations: Vec<_> = (0..access.len()).map(|i| Operation {
            name: format!("field{i}"), kind: OperationKind::Query, description: None,
            args: vec![], result_type: Some(TypeRef::Named("String".into())),
        }).collect();
        let authorized: Vec<_> = operations.iter().enumerate().filter(|(i, _)| *i != denied && access[*i]).map(|(_, op)| op.clone()).collect();
        let mut resolvers = ResolverMap::new();
        for op in &authorized { resolvers.insert((OperationKind::Query, op.name.clone()), Arc::new(CountingResolver(count.clone()))); }
        let runtime = Runtime::new(catalog(operations), catalog(authorized), resolvers).expect("authorized resolvers supplied");
        let query = format!("{{ {} }}", selected.iter().enumerate().map(|(i,n)| format!("result{i}: field{n}")).collect::<Vec<_>>().join(" "));
        let executor = tokio::runtime::Builder::new_current_thread().build().expect("runtime");
        let result = executor.block_on(runtime.execute(&query, &Map::new()));
        prop_assert_eq!(result.exit_code, 1);
        prop_assert_eq!(result.data, None);
        prop_assert!(result.errors.iter().all(|err| err.code.as_deref() == Some("CAPABILITY_DENIED")));
        prop_assert!(!result.errors.is_empty());
        prop_assert_eq!(count.load(Ordering::SeqCst), 0);
    }
}
