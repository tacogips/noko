use noko_plugin_wrike_core::{HttpExecutor, Secret, Tier};
use noko_tool_kit::{catalog::OperationKind, graphql::ResolverMap};
use serde_json::{Value, json};
use std::sync::Arc;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{body_string, method, path},
};

async fn run(field: &str, verb: &str, endpoint: &str, body: &str, args: Value) {
    let server = MockServer::start().await;
    Mock::given(method(verb))
        .and(path(endpoint))
        .and(body_string(body))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"data":[{"id":"fixture"}]})))
        .expect(1)
        .mount(&server)
        .await;
    let executor = Arc::new(
        HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Admin,
        )
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_admin::register_admin_resolvers(executor, &mut map).unwrap();
    let result = map
        .get(&(OperationKind::Mutation, field.to_owned()))
        .unwrap()
        .resolve(args.as_object().unwrap().clone())
        .await;
    assert!(result.is_ok(), "{field}: {result:?}");
    let error_server = MockServer::start().await;
    Mock::given(method(verb))
        .and(path(endpoint))
        .and(body_string(body))
        .respond_with(ResponseTemplate::new(400))
        .expect(1)
        .mount(&error_server)
        .await;
    let executor = Arc::new(
        HttpExecutor::new_for_test(
            url::Url::parse(&error_server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Admin,
        )
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_admin::register_admin_resolvers(executor, &mut map).unwrap();
    let error = map
        .get(&(OperationKind::Mutation, field.to_owned()))
        .unwrap()
        .resolve(args.as_object().unwrap().clone())
        .await
        .unwrap_err();
    assert_eq!(error.message, "mutation execution failed");
}
macro_rules! mutation_test {
    ($name:ident, $field:literal, $verb:literal, $path:literal, $body:literal, $args:expr) => {
        #[tokio::test]
        async fn $name() {
            run($field, $verb, $path, $body, $args).await;
        }
    };
}
mutation_test!(
    test_deletegroup,
    "deleteGroup",
    "DELETE",
    "/api/v4/groups/fixture",
    "",
    json!({"input": {"groupId": "fixture"}})
);
mutation_test!(
    test_deletespace,
    "deleteSpace",
    "DELETE",
    "/api/v4/spaces/fixture",
    "",
    json!({"input": {"spaceId": "fixture"}})
);
mutation_test!(
    test_deletefolder,
    "deleteFolder",
    "DELETE",
    "/api/v4/folders/fixture",
    "",
    json!({"input": {"folderId": "fixture"}})
);
mutation_test!(
    test_deleteproject,
    "deleteProject",
    "DELETE",
    "/api/v4/folders/fixture",
    "",
    json!({"input": {"projectId": "fixture"}})
);
mutation_test!(
    test_deletetask,
    "deleteTask",
    "DELETE",
    "/api/v4/tasks/fixture",
    "",
    json!({"input": {"taskId": "fixture"}})
);
mutation_test!(
    test_deletecomment,
    "deleteComment",
    "DELETE",
    "/api/v4/comments/fixture",
    "",
    json!({"input": {"commentId": "fixture"}})
);
mutation_test!(
    test_deleteattachment,
    "deleteAttachment",
    "DELETE",
    "/api/v4/attachments/fixture",
    "",
    json!({"input": {"attachmentId": "fixture"}})
);
mutation_test!(
    test_deletetimelog,
    "deleteTimelog",
    "DELETE",
    "/api/v4/timelogs/fixture",
    "",
    json!({"input": {"timelogId": "fixture"}})
);
mutation_test!(
    test_deletewebhook,
    "deleteWebhook",
    "DELETE",
    "/api/v4/webhooks/fixture",
    "",
    json!({"input": {"webhookId": "fixture"}})
);

#[tokio::test(flavor = "multi_thread")]
async fn writer_is_denied_admin_and_http_errors_are_mapped() {
    use noko_plugin_wrike_core::{Executor, executor::ExecutorError};
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/api/v4/tasks/fixture"))
        .respond_with(ResponseTemplate::new(400))
        .expect(1)
        .mount(&server)
        .await;
    let make = |tier| {
        HttpExecutor::new_for_test(
            url::Url::parse(&server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            tier,
        )
        .unwrap()
    };
    assert!(matches!(
        make(Tier::Writer).execute("tasks.delete", json!({"input":{"taskId":"fixture"}})),
        Err(ExecutorError::Unsupported)
    ));
    assert!(matches!(
        make(Tier::Reader).execute(
            "tasks.create",
            json!({"input":{"folderId":"fixture","title":"fixture"}})
        ),
        Err(ExecutorError::Unsupported)
    ));
    assert!(matches!(
        make(Tier::Admin).execute("tasks.delete", json!({"input":{"taskId":"fixture"}})),
        Err(ExecutorError::Rejected(400))
    ));
}
