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
            Tier::Writer,
        )
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor, &mut map).unwrap();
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
            Tier::Writer,
        )
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor, &mut map).unwrap();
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
    test_updatecontact,
    "updateContact",
    "PUT",
    "/api/v4/contacts/fixture",
    "",
    json!({"input": {"contactId": "fixture"}})
);
mutation_test!(
    test_updateuser,
    "updateUser",
    "PUT",
    "/api/v4/users/fixture",
    "",
    json!({"input": {"userId": "fixture"}})
);
mutation_test!(
    test_creategroup,
    "createGroup",
    "POST",
    "/api/v4/groups",
    "title=fixture",
    json!({"input": {"title": "fixture"}})
);
mutation_test!(
    test_updategroup,
    "updateGroup",
    "PUT",
    "/api/v4/groups/fixture",
    "",
    json!({"input": {"groupId": "fixture"}})
);
mutation_test!(
    test_updateaccount,
    "updateAccount",
    "PUT",
    "/api/v4/account",
    "",
    json!({"input": {}})
);
mutation_test!(
    test_createspace,
    "createSpace",
    "POST",
    "/api/v4/spaces",
    "title=fixture",
    json!({"input": {"title": "fixture"}})
);
mutation_test!(
    test_updatespace,
    "updateSpace",
    "PUT",
    "/api/v4/spaces/fixture",
    "",
    json!({"input": {"spaceId": "fixture"}})
);
mutation_test!(
    test_createfolder,
    "createFolder",
    "POST",
    "/api/v4/folders/fixture/folders",
    "title=fixture",
    json!({"input": {"parentFolderId": "fixture", "title": "fixture"}})
);
mutation_test!(
    test_updatefolder,
    "updateFolder",
    "PUT",
    "/api/v4/folders/fixture",
    "",
    json!({"input": {"folderId": "fixture"}})
);
mutation_test!(
    test_copyfolder,
    "copyFolder",
    "POST",
    "/api/v4/copy_folder/fixture",
    "parent=fixture&title=fixture",
    json!({"input": {"folderId": "fixture", "parentId": "fixture", "title": "fixture"}})
);
mutation_test!(
    test_createproject,
    "createProject",
    "POST",
    "/api/v4/folders/fixture/folders",
    "title=fixture&project=%7B%7D",
    json!({"input": {"parentFolderId": "fixture", "title": "fixture"}})
);
mutation_test!(
    test_updateproject,
    "updateProject",
    "PUT",
    "/api/v4/folders/fixture",
    "",
    json!({"input": {"projectId": "fixture"}})
);
mutation_test!(
    test_createproject_with_details,
    "createProject",
    "POST",
    "/api/v4/folders/fixture/folders",
    "title=fixture&project=%7B%22ownerIds%22%3A%5B%22owner%22%5D%2C%22startDate%22%3A%222026-01-01%22%7D",
    json!({"input": {"parentFolderId": "fixture", "title": "fixture", "ownerIds": ["owner"], "startDate": "2026-01-01"}})
);
mutation_test!(
    test_updateproject_with_details,
    "updateProject",
    "PUT",
    "/api/v4/folders/fixture",
    "project=%7B%22endDate%22%3A%222026-02-01%22%2C%22ownerIds%22%3A%5B%22owner%22%5D%7D",
    json!({"input": {"projectId": "fixture", "ownerIds": ["owner"], "endDate": "2026-02-01"}})
);
mutation_test!(
    test_createtask,
    "createTask",
    "POST",
    "/api/v4/folders/fixture/tasks",
    "title=fixture",
    json!({"input": {"folderId": "fixture", "title": "fixture"}})
);
mutation_test!(
    test_updatetask,
    "updateTask",
    "PUT",
    "/api/v4/tasks/fixture",
    "",
    json!({"input": {"taskId": "fixture"}})
);
mutation_test!(
    test_createcomment,
    "createComment",
    "POST",
    "/api/v4/tasks/fixture/comments",
    "text=fixture",
    json!({"scope": {"taskId": "fixture"}, "input": {"text": "fixture"}})
);
mutation_test!(
    test_updatecomment,
    "updateComment",
    "PUT",
    "/api/v4/comments/fixture",
    "text=fixture",
    json!({"input": {"commentId": "fixture", "text": "fixture"}})
);
mutation_test!(
    test_createtimelog,
    "createTimelog",
    "POST",
    "/api/v4/tasks/fixture/timelogs",
    "hours=1&trackedDate=fixture&comment=fixture",
    json!({"input": {"taskId": "fixture", "hours": 1, "trackedDate": "fixture", "comment": "fixture"}})
);
mutation_test!(
    test_updatetimelog,
    "updateTimelog",
    "PUT",
    "/api/v4/timelogs/fixture",
    "",
    json!({"input": {"timelogId": "fixture"}})
);
mutation_test!(
    test_createcustomfield,
    "createCustomField",
    "POST",
    "/api/v4/customfields",
    "title=fixture&type=fixture",
    json!({"input": {"title": "fixture", "type": "fixture"}})
);
mutation_test!(
    test_updatecustomfield,
    "updateCustomField",
    "PUT",
    "/api/v4/customfields/fixture",
    "",
    json!({"input": {"customFieldId": "fixture"}})
);
mutation_test!(
    test_createworkflow,
    "createWorkflow",
    "POST",
    "/api/v4/workflows",
    "name=fixture",
    json!({"input": {"name": "fixture"}})
);
mutation_test!(
    test_updateworkflow,
    "updateWorkflow",
    "PUT",
    "/api/v4/workflows/fixture",
    "",
    json!({"input": {"workflowId": "fixture"}})
);
mutation_test!(
    test_createwebhook,
    "createWebhook",
    "POST",
    "/api/v4/webhooks",
    "hookUrl=fixture",
    json!({"input": {"hookUrl": "fixture"}})
);
mutation_test!(
    test_updatewebhookstatus,
    "updateWebhookStatus",
    "PUT",
    "/api/v4/webhooks/fixture",
    "status=Active",
    json!({"input": {"webhookId": "fixture", "status": "Active"}})
);

async fn upload(field: &str, verb: &str, endpoint: &str, args: Value) {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    std::fs::write(
        directory.path().join("fixture.txt"),
        b"synthetic attachment",
    )
    .unwrap();
    let server = MockServer::start().await;
    Mock::given(method(verb))
        .and(path(endpoint))
        .and(body_string("synthetic attachment"))
        .and(wiremock::matchers::header("x-file-name", "fixture.txt"))
        .and(wiremock::matchers::header(
            "content-type",
            "application/octet-stream",
        ))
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
        .unwrap()
        .with_input_directory(&root)
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor, &mut map).unwrap();
    let result = map
        .get(&(OperationKind::Mutation, field.to_owned()))
        .unwrap()
        .resolve(args.as_object().unwrap().clone())
        .await;
    assert!(result.is_ok(), "{field}: {result:?}");
    let error_server = MockServer::start().await;
    Mock::given(method(verb))
        .and(path(endpoint))
        .and(body_string("synthetic attachment"))
        .respond_with(ResponseTemplate::new(400))
        .expect(1)
        .mount(&error_server)
        .await;
    let executor = Arc::new(
        HttpExecutor::new_for_test(
            url::Url::parse(&error_server.uri()).unwrap(),
            Secret::new("synthetic-token".into()),
            Tier::Writer,
        )
        .unwrap()
        .with_input_directory(&root)
        .unwrap(),
    );
    let mut map = ResolverMap::new();
    noko_plugin_wrike_write::register_write_resolvers(executor, &mut map).unwrap();
    let error = map
        .get(&(OperationKind::Mutation, field.to_owned()))
        .unwrap()
        .resolve(args.as_object().unwrap().clone())
        .await
        .unwrap_err();
    assert_eq!(error.message, "mutation execution failed");
}

#[tokio::test]
async fn test_uploadtaskattachment() {
    upload(
        "uploadTaskAttachment",
        "POST",
        "/api/v4/tasks/fixture/attachments",
        json!({"input":{"taskId":"fixture","filePath":"fixture.txt"}}),
    )
    .await;
}
#[tokio::test]
async fn test_uploadfolderattachment() {
    upload(
        "uploadFolderAttachment",
        "POST",
        "/api/v4/folders/fixture/attachments",
        json!({"input":{"folderId":"fixture","filePath":"fixture.txt"}}),
    )
    .await;
}
#[test]
fn test_updateattachment() {
    use noko_plugin_wrike_core::{Executor, executor::ExecutorError};
    let executor = HttpExecutor::new(
        url::Url::parse("https://www.wrike.com/api/v4").unwrap(),
        Secret::new("synthetic-token".into()),
        Tier::Writer,
    )
    .unwrap();
    assert!(matches!(
        executor.execute(
            "attachments.update",
            json!({"input":{"attachmentId":"fixture","filePath":"fixture.txt"}})
        ),
        Err(ExecutorError::Unsupported)
    ));
}
