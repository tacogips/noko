#![forbid(unsafe_code)]

use std::time::Duration;

use noko_plugin_gmail_core::{
    client::GmailHttpClient,
    context::{GmailCallContext, GmailCallError},
};
use noko_plugin_gmail_mailbox::execute_mailbox_mutation;
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

fn context() -> GmailCallContext {
    let cancel = CancellationToken::new();
    cancel.cancel();
    GmailCallContext::new(
        GmailHttpClient::new(Duration::from_secs(1)),
        "synthetic".into(),
        cancel,
        0,
    )
}

async fn invalid(name: &str, args: Value) {
    let ctx = context();
    let args: Map<String, Value> = args.as_object().unwrap().clone();
    assert!(
        matches!(
            execute_mailbox_mutation(name, &ctx, &args).await,
            Err(GmailCallError::InvalidArgument)
        ),
        "{name} {args:?}"
    );
}

#[tokio::test]
async fn rejects_unsafe_resource_ids_before_dispatch() {
    for id in [
        "",
        "abc/trash",
        "abc/attachments/x",
        "x?y",
        "x#y",
        "%2f",
        "..",
    ] {
        for name in [
            "modifyMessageLabels",
            "modifyThreadLabels",
            "trashMessage",
            "untrashMessage",
            "trashThread",
            "untrashThread",
            "deleteMessage",
            "deleteThread",
            "updateLabel",
            "deleteLabel",
        ] {
            invalid(name, json!({"id": id, "confirm": true, "label": {"name": "test"}, "addLabelIds": [], "removeLabelIds": []})).await;
        }
    }
}

#[tokio::test]
async fn requires_confirmation_for_permanent_deletions() {
    for confirm in [Value::Null, json!(false)] {
        for name in ["deleteMessage", "deleteThread"] {
            invalid(name, json!({"id": "safe", "confirm": confirm})).await;
        }
        invalid(
            "batchDeleteMessages",
            json!({"ids": ["safe"], "confirm": confirm}),
        )
        .await;
    }
}

#[tokio::test]
async fn rejects_duplicate_and_oversized_batches() {
    let ids: Vec<_> = (0..1001).map(|i| format!("id{i}")).collect();
    let labels: Vec<_> = (0..101).map(|i| format!("label{i}")).collect();
    for name in ["batchModifyMessageLabels", "batchDeleteMessages"] {
        invalid(
            name,
            json!({"ids": ids, "confirm": true, "addLabelIds": [], "removeLabelIds": []}),
        )
        .await;
        invalid(name, json!({"ids": ["same", "same"], "confirm": true, "addLabelIds": [], "removeLabelIds": []})).await;
    }
    for name in ["batchModifyMessageLabels", "batchDeleteMessages"] {
        invalid(
            name,
            json!({"ids": ["abc/trash"], "confirm": true, "addLabelIds": [], "removeLabelIds": []}),
        )
        .await;
    }
    for name in [
        "modifyMessageLabels",
        "modifyThreadLabels",
        "batchModifyMessageLabels",
    ] {
        invalid(
            name,
            json!({"id": "safe", "ids": ["safe"], "addLabelIds": labels, "removeLabelIds": []}),
        )
        .await;
        invalid(name, json!({"id": "safe", "ids": ["safe"], "addLabelIds": ["same", "same"], "removeLabelIds": []})).await;
        invalid(name, json!({"id": "safe", "ids": ["safe"], "addLabelIds": ["bad/label"], "removeLabelIds": []})).await;
    }
}

async fn system_label_error(name: &str, args: Value) {
    let args = args.as_object().unwrap().clone();
    let error = execute_mailbox_mutation(name, &context(), &args)
        .await
        .unwrap_err();
    assert!(matches!(error, GmailCallError::SystemLabel));
    assert_eq!(error.exit_code(), 2);
    assert_eq!(error.to_string(), "SYSTEM_LABEL");
}

#[tokio::test]
async fn refuses_to_delete_system_labels() {
    for id in [
        "INBOX",
        "SENT",
        "TRASH",
        "SPAM",
        "DRAFT",
        "UNREAD",
        "STARRED",
        "IMPORTANT",
    ] {
        system_label_error("deleteLabel", json!({"id": id})).await;
    }
}

#[test]
fn catalog_and_resolvers_cover_all_mutations() {
    use noko_plugin_gmail_mailbox::{mailbox_catalog_entries, register_mailbox_resolvers};
    use noko_tool_kit::{catalog::OperationKind, graphql::ResolverMap};
    use std::sync::Arc;

    let expected = [
        "modifyMessageLabels",
        "modifyThreadLabels",
        "batchModifyMessageLabels",
        "trashMessage",
        "untrashMessage",
        "trashThread",
        "untrashThread",
        "deleteMessage",
        "deleteThread",
        "batchDeleteMessages",
        "createLabel",
        "updateLabel",
        "deleteLabel",
    ];
    let catalog = mailbox_catalog_entries();
    let mut resolvers = ResolverMap::new();
    register_mailbox_resolvers(&mut resolvers, Arc::new(context()));
    assert_eq!(catalog.len(), expected.len());
    assert_eq!(resolvers.len(), expected.len());
    for name in expected {
        assert!(
            catalog.iter().any(
                |operation| operation.kind == OperationKind::Mutation && operation.name == name
            )
        );
        assert!(resolvers.contains_key(&(OperationKind::Mutation, name.to_owned())));
    }
}

#[tokio::test]
async fn refuses_to_update_system_labels() {
    for id in [
        "INBOX",
        "SENT",
        "DRAFT",
        "SPAM",
        "TRASH",
        "STARRED",
        "IMPORTANT",
        "UNREAD",
        "CATEGORY_FUTURE",
    ] {
        system_label_error("updateLabel", json!({"id": id, "label": {"name": "x"}})).await;
    }
}
