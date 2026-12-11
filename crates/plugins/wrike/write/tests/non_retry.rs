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
    Mock::given(method("POST"))
        .and(path("/api/v4/folders/fixture/tasks"))
        .respond_with(ResponseTemplate::new(503))
        .expect(1)
        .mount(&server)
        .await;
    let executor = Arc::new(ObservedExecutor {
        inner: HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Writer,
        )
        .unwrap(),
        outcome_unknown: AtomicBool::new(false),
    });
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor.clone(), &mut map).unwrap();
    let error = map
        .get(&(OperationKind::Mutation, "createTask".to_owned()))
        .unwrap()
        .resolve(
            json!({"input":{"folderId":"fixture","title":"fixture"}})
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

#[tokio::test]
async fn update_task_encodes_identifier_array_as_json_form_value() {
    let server = MockServer::start().await;
    Mock::given(method("PUT"))
        .and(path("/api/v4/tasks/fixture"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":[{"id":"fixture"}]})))
        .expect(1)
        .mount(&server)
        .await;
    let executor = Arc::new(
        HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Writer,
        )
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor, &mut map).unwrap();
    let result = map
        .get(&(OperationKind::Mutation, "updateTask".to_owned()))
        .unwrap()
        .resolve(
            json!({"input":{"taskId":"fixture","addResponsibleIds":["person1","person2"]}})
                .as_object()
                .unwrap()
                .clone(),
        )
        .await;
    assert!(result.is_ok(), "{result:?}");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(
        String::from_utf8_lossy(&requests[0].body),
        "addResponsibles=%5B%22person1%22%2C%22person2%22%5D"
    );
    server.verify().await;
}
