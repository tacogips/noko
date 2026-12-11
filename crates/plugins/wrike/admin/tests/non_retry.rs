use noko_plugin_wrike_core::{Executor, HttpExecutor, Secret, Tier, executor::ExecutorError};
use noko_tool_kit::{catalog::OperationKind, graphql::ResolverMap};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

struct ObservedExecutor {
    inner: HttpExecutor,
    outcome_unknown: AtomicBool,
}

impl Executor for ObservedExecutor {
    type Error = ExecutorError;

    fn execute(&self, capability_id: &str, args: Value) -> Result<Value, Self::Error> {
        let result = self.inner.execute(capability_id, args);
        self.outcome_unknown.store(
            matches!(result, Err(ExecutorError::OutcomeUnknown)),
            Ordering::SeqCst,
        );
        result
    }
}

#[tokio::test]
async fn mutation_failure_is_not_retried() {
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/api/v4/tasks/fixture"))
        .respond_with(ResponseTemplate::new(503))
        .expect(1)
        .mount(&server)
        .await;
    let executor = Arc::new(ObservedExecutor {
        inner: HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Admin,
        )
        .unwrap(),
        outcome_unknown: AtomicBool::new(false),
    });
    let mut map = ResolverMap::new();
    noko_plugin_wrike_admin::register_admin_resolvers(executor.clone(), &mut map).unwrap();
    let error = map
        .get(&(OperationKind::Mutation, "deleteTask".to_owned()))
        .unwrap()
        .resolve(
            json!({"input":{"taskId":"fixture"}})
                .as_object()
                .unwrap()
                .clone(),
        )
        .await
        .unwrap_err();
    assert_eq!(error.message, "mutation execution failed");
    assert!(executor.outcome_unknown.load(Ordering::SeqCst));
    server.verify().await;
}
