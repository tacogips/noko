use noko_plugin_wrike_core::{Executor, HttpExecutor, Secret, Tier};
use noko_plugin_wrike_read::{metadata, register_read_resolvers};
use noko_tool_kit::{catalog::OperationKind, graphql::ResolverMap};
use serde_json::{Value, json};
use std::sync::Arc;
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{method, path},
};

fn executor(origin: &str) -> HttpExecutor {
    HttpExecutor::new_for_test(
        url::Url::parse(origin).unwrap(),
        Secret::new("fixture-token".into()),
        Tier::Reader,
    )
    .unwrap()
}

// Explicit catalog expectations keep endpoint and output checks independent of the mock.
fn expected_definition(id: &str) -> (&'static str, Value) {
    match id {
        "contacts.list" => (
            "/contacts",
            json!({"id":"fixture","firstName":null,"lastName":null,"type":null,"profiles":null,"avatarUrl":null,"timezone":null,"locale":null,"deleted":null,"memberIds":null,"metadata":null,"myTeam":null,"title":"visible","companyName":null,"phone":null,"location":null}),
        ),
        "contacts.get" => (
            "/contacts/{contactId}",
            json!({"id":"fixture","firstName":null,"lastName":null,"type":null,"profiles":null,"avatarUrl":null,"timezone":null,"locale":null,"deleted":null,"memberIds":null,"metadata":null,"myTeam":null,"title":"visible","companyName":null,"phone":null,"location":null}),
        ),
        "contacts.history" => (
            "/contacts/{contactIds}/contacts_history",
            json!({"id":"fixture","billRateHistory":null,"costRateHistory":null}),
        ),
        "users.get" => (
            "/users/{userId}",
            json!({"id":"fixture","firstName":null,"lastName":null,"type":null,"profiles":null,"avatarUrl":null,"timezone":null,"locale":null,"deleted":null,"me":null,"memberIds":null,"myTeam":null,"title":"visible","companyName":null,"phone":null,"location":null}),
        ),
        "users.types.list" => (
            "/user_types",
            json!({"id":"fixture","title":"visible","licenseType":null}),
        ),
        "groups.list" => (
            "/groups",
            json!({"id":"fixture","accountId":null,"title":"visible","memberIds":null,"childIds":null,"parentIds":null,"avatarUrl":null,"myTeam":null,"metadata":null}),
        ),
        "groups.get" => (
            "/groups/{groupId}",
            json!({"id":"fixture","accountId":null,"title":"visible","memberIds":null,"childIds":null,"parentIds":null,"avatarUrl":null,"myTeam":null,"metadata":null}),
        ),
        "account.get" => (
            "/account",
            json!({"id":"fixture","name":null,"dateFormat":null,"firstDayOfWeek":null,"workDays":null,"rootFolderId":null,"recycleBinId":null,"createdDate":null,"subscription":null,"metadata":null}),
        ),
        "accessRoles.list" => (
            "/access_roles",
            json!({"id":"fixture","title":"visible","description":null}),
        ),
        "spaces.list" => (
            "/spaces",
            json!({"id":"fixture","title":"visible","avatarUrl":null,"accessType":null,"archived":null,"guestRoleId":null,"defaultProjectWorkflowId":null,"defaultTaskWorkflowId":null,"description":null,"members":null}),
        ),
        "spaces.get" => (
            "/spaces/{spaceId}",
            json!({"id":"fixture","title":"visible","avatarUrl":null,"accessType":null,"archived":null,"guestRoleId":null,"defaultProjectWorkflowId":null,"defaultTaskWorkflowId":null,"description":null,"members":null}),
        ),
        "folders.list" => (
            "/folders",
            json!({"id":"fixture","accountId":null,"title":"visible","createdDate":null,"updatedDate":null,"description":null,"sharedIds":null,"parentIds":null,"childIds":null,"superParentIds":null,"scope":null,"hasAttachments":null,"permalink":null,"workflowId":null,"space":null,"color":null,"project":null,"customFields":null,"metadata":null}),
        ),
        "folders.get" => (
            "/folders/{folderId}",
            json!({"id":"fixture","accountId":null,"title":"visible","createdDate":null,"updatedDate":null,"description":null,"sharedIds":null,"parentIds":null,"childIds":null,"superParentIds":null,"scope":null,"hasAttachments":null,"permalink":null,"workflowId":null,"space":null,"color":null,"project":null,"customFields":null,"metadata":null}),
        ),
        "folders.history" => (
            "/folders/{folderIds}/folders_history",
            json!({"id":"fixture","project":null}),
        ),
        "projects.list" => (
            "/folders",
            json!({"id":"fixture","accountId":null,"title":"visible","createdDate":null,"updatedDate":null,"description":null,"sharedIds":null,"parentIds":null,"childIds":null,"superParentIds":null,"scope":null,"hasAttachments":null,"permalink":null,"workflowId":null,"space":null,"color":null,"project":null,"customFields":null,"metadata":null}),
        ),
        "projects.get" => (
            "/folders/{projectId}",
            json!({"id":"fixture","accountId":null,"title":"visible","createdDate":null,"updatedDate":null,"description":null,"sharedIds":null,"parentIds":null,"childIds":null,"superParentIds":null,"scope":null,"hasAttachments":null,"permalink":null,"workflowId":null,"space":null,"color":null,"project":null,"customFields":null,"metadata":null}),
        ),
        "tasks.list" => (
            "/tasks",
            json!({"id":"fixture","accountId":null,"title":"visible","description":null,"briefDescription":null,"status":null,"importance":null,"createdDate":null,"updatedDate":null,"completedDate":null,"dates":null,"scope":null,"authorIds":null,"responsibleIds":null,"customStatusId":null,"hasAttachments":null,"permalink":null,"priority":null,"followedByMe":null,"followerIds":null,"superTaskIds":null,"subTaskIds":null,"dependencyIds":null,"parentIds":null,"superParentIds":null,"sharedIds":null,"customFields":null,"metadata":null}),
        ),
        "tasks.get" => (
            "/tasks/{taskId}",
            json!({"id":"fixture","accountId":null,"title":"visible","description":null,"briefDescription":null,"status":null,"importance":null,"createdDate":null,"updatedDate":null,"completedDate":null,"dates":null,"scope":null,"authorIds":null,"responsibleIds":null,"customStatusId":null,"hasAttachments":null,"permalink":null,"priority":null,"followedByMe":null,"followerIds":null,"superTaskIds":null,"subTaskIds":null,"dependencyIds":null,"parentIds":null,"superParentIds":null,"sharedIds":null,"customFields":null,"metadata":null}),
        ),
        "tasks.history" => (
            "/tasks/{taskIds}/tasks_history",
            json!({"id":"fixture","plannedCost":null,"plannedFees":null,"actualCost":null,"actualFees":null}),
        ),
        "comments.list" => (
            "/comments",
            json!({"id":"fixture","authorId":null,"text":null,"createdDate":null,"updatedDate":null,"taskId":null,"folderId":null,"type":null}),
        ),
        "comments.get" => (
            "/comments/{commentId}",
            json!({"id":"fixture","authorId":null,"text":null,"createdDate":null,"updatedDate":null,"taskId":null,"folderId":null,"type":null}),
        ),
        "attachments.list" => (
            "/attachments",
            json!({"id":"fixture","authorId":null,"name":null,"createdDate":null,"version":null,"type":null,"contentType":null,"size":null,"taskId":null,"folderId":null,"commentId":null,"currentAttachmentId":null,"previewUrl":null,"url":null,"width":null,"height":null}),
        ),
        "attachments.get" => (
            "/attachments/{attachmentId}",
            json!({"id":"fixture","authorId":null,"name":null,"createdDate":null,"version":null,"type":null,"contentType":null,"size":null,"taskId":null,"folderId":null,"commentId":null,"currentAttachmentId":null,"previewUrl":null,"url":null,"width":null,"height":null}),
        ),
        "attachments.url" => (
            "/attachments/{attachmentId}/url",
            json!({"id":"fixture","url":null,"name":null,"contentType":null,"size":null}),
        ),
        "attachments.download" => (
            "/attachments/{attachmentId}/download",
            json!({"path":"fixture","byteCount":1,"contentType":null}),
        ),
        "attachments.preview" => (
            "/attachments/{attachmentId}/preview",
            json!({"path":"fixture","byteCount":1,"contentType":null}),
        ),
        "timelogs.list" => (
            "/timelogs",
            json!({"id":"fixture","taskId":null,"userId":null,"categoryId":null,"billingType":null,"hours":null,"createdDate":null,"updatedDate":null,"trackedDate":null,"comment":null,"approvalStatus":null,"exportStatus":null}),
        ),
        "timelogs.get" => (
            "/timelogs/{timelogId}",
            json!({"id":"fixture","taskId":null,"userId":null,"categoryId":null,"billingType":null,"hours":null,"createdDate":null,"updatedDate":null,"trackedDate":null,"comment":null,"approvalStatus":null,"exportStatus":null}),
        ),
        "customFields.list" => (
            "/customfields",
            json!({"id":"fixture","accountId":null,"title":"visible","type":null,"spaceId":null,"sharedIds":null,"settings":null}),
        ),
        "customFields.get" => (
            "/customfields/{customFieldId}",
            json!({"id":"fixture","accountId":null,"title":"visible","type":null,"spaceId":null,"sharedIds":null,"settings":null}),
        ),
        "workflows.list" => (
            "/workflows",
            json!({"id":"fixture","name":null,"standard":null,"hidden":null,"customStatuses":null}),
        ),
        "webhooks.list" => (
            "/webhooks",
            json!({"id":"fixture","accountId":null,"folderId":null,"spaceId":null,"hookUrl":null,"status":null,"events":null,"recursive":null}),
        ),
        "webhooks.get" => (
            "/webhooks/{webhookId}",
            json!({"id":"fixture","accountId":null,"folderId":null,"spaceId":null,"hookUrl":null,"status":null,"events":null,"recursive":null}),
        ),
        _ => panic!("unexpected operation: {id}"),
    }
}

async fn verify(
    field: &'static str,
    capability: &'static str,
    endpoint: &'static str,
    args: Value,
) {
    let (expected_template, shaped) = expected_definition(capability);
    let definition = metadata()
        .unwrap()
        .into_iter()
        .find(|d| d["id"] == capability)
        .unwrap();
    assert_eq!(definition["pathTemplate"], expected_template);
    let kind = definition["result"]["kind"].as_str().unwrap();
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(format!("/api/v4{endpoint}")))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"data":[{"id":"fixture", "title":"visible"}], "nextPageToken":"next-fixture"}),
        ))
        .expect(1)
        .mount(&server)
        .await;
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let executor = Arc::new(
        executor(&server.uri())
            .with_output_directory(&root)
            .unwrap(),
    );
    let mut resolvers = ResolverMap::new();
    register_read_resolvers(executor, &mut resolvers).unwrap();
    let resolver = resolvers
        .get(&(OperationKind::Query, field.to_string()))
        .expect("resolver registered");
    let result = resolver.resolve(args.as_object().unwrap().clone()).await;
    if field == "attachmentDownload" || field == "attachmentPreview" {
        assert!(root.join("fixture").is_file());
    }
    let mut shaped = shaped;
    if kind == "fileOutput" {
        shaped["byteCount"] = json!(std::fs::read(root.join("fixture")).unwrap().len());
        shaped["contentType"] = json!("application/json");
    }
    let expected_result = match kind {
        "single" | "fileOutput" => shaped,
        "list" => json!([shaped]),
        "connection" => {
            json!({"pageInfo":{"resultCount":1,"nextPageToken":"next-fixture"},"nodes":[shaped]})
        }
        _ => panic!("unexpected result kind: {kind}"),
    };
    assert_eq!(result.unwrap(), expected_result, "{field}");
    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 1);
    let query: std::collections::HashMap<_, _> =
        received[0].url.query_pairs().into_owned().collect();
    if field == "tasks" || field == "timelogs" {
        assert_eq!(
            query.get("pageSize").map(String::as_str),
            Some(if args["page"]["pageSize"] == 25 {
                "25"
            } else {
                "100"
            })
        );
    }
    if args["page"]["nextPageToken"] == "cursor" {
        assert_eq!(
            query.get("nextPageToken").map(String::as_str),
            Some("cursor")
        );
    }
}

macro_rules! operation_test {
    ($name:ident, $field:literal, $id:literal, $path:literal, $args:expr) => {
        #[tokio::test(flavor = "multi_thread")]
        async fn $name() {
            verify($field, $id, $path, $args).await;
        }
    };
}
operation_test!(
    test_contacts,
    "contacts",
    "contacts.list",
    "/contacts",
    json!({})
);
operation_test!(
    test_contact,
    "contact",
    "contacts.get",
    "/contacts/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_contacts_history,
    "contactsHistory",
    "contacts.history",
    "/contacts/fixture/contacts_history",
    json!({"ids":["fixture"]})
);
operation_test!(
    test_user,
    "user",
    "users.get",
    "/users/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_user_types,
    "userTypes",
    "users.types.list",
    "/user_types",
    json!({})
);
operation_test!(test_groups, "groups", "groups.list", "/groups", json!({}));
operation_test!(
    test_group,
    "group",
    "groups.get",
    "/groups/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_account,
    "account",
    "account.get",
    "/account",
    json!({})
);
operation_test!(
    test_access_roles,
    "accessRoles",
    "accessRoles.list",
    "/access_roles",
    json!({})
);
operation_test!(test_spaces, "spaces", "spaces.list", "/spaces", json!({}));
operation_test!(
    test_space,
    "space",
    "spaces.get",
    "/spaces/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_folders,
    "folders",
    "folders.list",
    "/folders",
    json!({})
);
operation_test!(
    test_folder,
    "folder",
    "folders.get",
    "/folders/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_folders_history,
    "foldersHistory",
    "folders.history",
    "/folders/fixture/folders_history",
    json!({"ids":["fixture"]})
);
operation_test!(
    test_projects,
    "projects",
    "projects.list",
    "/folders",
    json!({})
);
operation_test!(
    test_project,
    "project",
    "projects.get",
    "/folders/fixture",
    json!({"id":"fixture"})
);
operation_test!(test_tasks, "tasks", "tasks.list", "/tasks", json!({}));
operation_test!(
    test_task,
    "task",
    "tasks.get",
    "/tasks/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_tasks_history,
    "tasksHistory",
    "tasks.history",
    "/tasks/fixture/tasks_history",
    json!({"ids":["fixture"]})
);
operation_test!(
    test_comments,
    "comments",
    "comments.list",
    "/comments",
    json!({})
);
operation_test!(
    test_comment,
    "comment",
    "comments.get",
    "/comments/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_attachments,
    "attachments",
    "attachments.list",
    "/attachments",
    json!({})
);
operation_test!(
    test_attachment,
    "attachment",
    "attachments.get",
    "/attachments/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_attachment_download_url,
    "attachmentDownloadUrl",
    "attachments.url",
    "/attachments/fixture/url",
    json!({"id":"fixture"})
);
operation_test!(
    test_attachment_download,
    "attachmentDownload",
    "attachments.download",
    "/attachments/fixture/download",
    json!({"id":"fixture","destination":"fixture"})
);
operation_test!(
    test_attachment_preview,
    "attachmentPreview",
    "attachments.preview",
    "/attachments/fixture/preview",
    json!({"id":"fixture","destination":"fixture"})
);
operation_test!(
    test_timelogs,
    "timelogs",
    "timelogs.list",
    "/timelogs",
    json!({})
);
operation_test!(
    test_timelog,
    "timelog",
    "timelogs.get",
    "/timelogs/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_custom_fields,
    "customFields",
    "customFields.list",
    "/customfields",
    json!({})
);
operation_test!(
    test_custom_field,
    "customField",
    "customFields.get",
    "/customfields/fixture",
    json!({"id":"fixture"})
);
operation_test!(
    test_workflows,
    "workflows",
    "workflows.list",
    "/workflows",
    json!({})
);
operation_test!(
    test_webhooks,
    "webhooks",
    "webhooks.list",
    "/webhooks",
    json!({})
);
operation_test!(
    test_webhook,
    "webhook",
    "webhooks.get",
    "/webhooks/fixture",
    json!({"id":"fixture"})
);

#[tokio::test(flavor = "multi_thread")]
async fn registration_matches_metadata_and_rejects_unknown_fields() {
    let executor = Arc::new(executor("http://127.0.0.1:1/"));
    let mut resolvers = ResolverMap::new();
    register_read_resolvers(executor, &mut resolvers).unwrap();
    let definitions = metadata().unwrap();
    assert_eq!(resolvers.len(), 33);
    for definition in definitions {
        assert!(resolvers.contains_key(&(
            OperationKind::Query,
            definition["field"].as_str().unwrap().to_owned()
        )));
    }
    assert!(!resolvers.contains_key(&(OperationKind::Query, "unknownField".into())));
}

#[test]
fn selection_projection_excludes_unrequested_fields() {
    let document = noko_plugin_wrike_core::graphql::parse("{ task { label: title } }").unwrap();
    let projected = noko_tool_kit::graphql::projection::project(
        &json!({"title":"visible", "hidden":"secret"}),
        &document.fields[0].selection,
    )
    .unwrap();
    assert_eq!(projected, json!({"label":"visible"}));
}

#[test]
fn correlation_traversal_stops_after_ten_reader_pages() {
    use noko_plugin_wrike_core::ReconcileOutcome;
    use noko_plugin_wrike_read::Client;
    use std::sync::atomic::{AtomicUsize, Ordering};
    struct Pages(Arc<AtomicUsize>);
    impl Executor for Pages {
        type Error = ();
        fn execute(&self, capability: &str, args: Value) -> Result<Value, Self::Error> {
            assert_eq!(capability, "tasks.list");
            assert_eq!(args["page"]["pageSize"], 100);
            let page = self.0.fetch_add(1, Ordering::SeqCst) + 1;
            Ok(json!({"data": [], "nextPageToken": page.to_string()}))
        }
    }
    let count = Arc::new(AtomicUsize::new(0));
    let client = Client::new(Pages(Arc::clone(&count)));
    let result = client.reconcile_tasks("fixture", |_| true).unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 10);
    assert_eq!(result, ReconcileOutcome::RemainUncertain);
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_arguments_and_excessive_page_sizes_fail_closed() {
    let executor = Arc::new(executor("http://127.0.0.1:1/"));
    let mut resolvers = ResolverMap::new();
    register_read_resolvers(executor, &mut resolvers).unwrap();
    let resolver = resolvers
        .get(&(OperationKind::Query, "tasks".into()))
        .unwrap();
    for args in [json!({"unknown":true}), json!({"page":{"pageSize":1001}})] {
        let error = resolver
            .resolve(args.as_object().unwrap().clone())
            .await
            .unwrap_err();
        assert_eq!(error.message, "invalid read arguments");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn forwards_optional_scope_page_and_history_arguments() {
    verify(
        "tasks",
        "tasks.list",
        "/folders/folder/tasks",
        json!({
            "scope":{"folderId":"folder"}, "page":{"pageSize":25,"nextPageToken":"cursor"},
            "responsibles":["one","two"], "updatedDate":{"start":"2025-01-01"}
        }),
    )
    .await;
    verify(
        "contactsHistory",
        "contacts.history",
        "/contacts/fixture%2Cother/contacts_history",
        json!({
            "ids":["fixture","other"], "fields":["billRate"], "updatedDate":{"start":"2025-01-01"}
        }),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn malformed_upstream_responses_fail_closed() {
    struct Response(Value);
    impl Executor for Response {
        type Error = ();
        fn execute(&self, _: &str, _: Value) -> Result<Value, ()> {
            Ok(self.0.clone())
        }
    }
    for (field, args, response) in [
        ("contact", json!({"id":"fixture"}), json!({"data":[{}]})),
        (
            "contact",
            json!({"id":"fixture"}),
            json!({"data":[{"id":42}]}),
        ),
        ("contacts", json!({}), json!({"data":[{}]})),
        ("contacts", json!({}), json!({"data":[{"id":42}]})),
        (
            "contact",
            json!({"id":"fixture"}),
            json!({"data":[{"id":"one"},{"id":"two"}]}),
        ),
    ] {
        let mut resolvers = ResolverMap::new();
        register_read_resolvers(Arc::new(Response(response)), &mut resolvers).unwrap();
        let error = resolvers[&(OperationKind::Query, field.into())]
            .resolve(args.as_object().unwrap().clone())
            .await
            .unwrap_err();
        assert_eq!(error.message, "invalid read response", "{field}");
    }
}
