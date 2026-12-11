#![forbid(unsafe_code)]

use http::Method;
use noko_plugin_gmail_mailbox::plan_mailbox_mutation;
use serde_json::{Value, json};

fn check(name: &str, args: Value, method: Method, path: &str, body: Option<Value>) {
    let planned = plan_mailbox_mutation(name, args.as_object().unwrap()).unwrap();
    assert_eq!(planned, (method, path.to_owned(), body), "{name}");
}

macro_rules! request_test {
    ($test:ident, $name:literal, $method:expr, $path:literal, $body:expr) => {
        #[test]
        fn $test() {
            let args = json!({"id": "m1", "ids": ["m1", "m2"], "confirm": true,
                "addLabelIds": ["Label_1"], "removeLabelIds": ["Label_2"],
                "label": {"name": "Work", "labelListVisibility": "labelShow"}});
            check($name, args, $method, $path, $body);
        }
    };
}

request_test!(
    modify_message,
    "modifyMessageLabels",
    Method::POST,
    "messages/m1/modify",
    Some(json!({"addLabelIds": ["Label_1"], "removeLabelIds": ["Label_2"]}))
);
request_test!(
    modify_thread,
    "modifyThreadLabels",
    Method::POST,
    "threads/m1/modify",
    Some(json!({"addLabelIds": ["Label_1"], "removeLabelIds": ["Label_2"]}))
);
request_test!(
    batch_modify,
    "batchModifyMessageLabels",
    Method::POST,
    "messages/batchModify",
    Some(json!({"ids": ["m1", "m2"], "addLabelIds": ["Label_1"], "removeLabelIds": ["Label_2"]}))
);
request_test!(
    trash_message,
    "trashMessage",
    Method::POST,
    "messages/m1/trash",
    None
);
request_test!(
    untrash_message,
    "untrashMessage",
    Method::POST,
    "messages/m1/untrash",
    None
);
request_test!(
    trash_thread,
    "trashThread",
    Method::POST,
    "threads/m1/trash",
    None
);
request_test!(
    untrash_thread,
    "untrashThread",
    Method::POST,
    "threads/m1/untrash",
    None
);
request_test!(
    delete_message,
    "deleteMessage",
    Method::DELETE,
    "messages/m1",
    None
);
request_test!(
    delete_thread,
    "deleteThread",
    Method::DELETE,
    "threads/m1",
    None
);
request_test!(
    batch_delete,
    "batchDeleteMessages",
    Method::POST,
    "messages/batchDelete",
    Some(json!({"ids": ["m1", "m2"]}))
);
request_test!(
    create_label,
    "createLabel",
    Method::POST,
    "labels",
    Some(json!({"name": "Work", "labelListVisibility": "labelShow"}))
);
request_test!(
    update_label,
    "updateLabel",
    Method::PATCH,
    "labels/m1",
    Some(json!({"name": "Work", "labelListVisibility": "labelShow"}))
);
request_test!(
    delete_label,
    "deleteLabel",
    Method::DELETE,
    "labels/m1",
    None
);

#[test]
fn plans_label_identifier() {
    check(
        "updateLabel",
        json!({"id": "Label_1", "label": {"name": "Work"}}),
        Method::PATCH,
        "labels/Label_1",
        Some(json!({"name": "Work"})),
    );
}

#[test]
fn accepts_exact_batch_limits() {
    let ids: Vec<_> = (0..1000).map(|i| format!("m{i}")).collect();
    let add: Vec<_> = (0..100).map(|i| format!("add{i}")).collect();
    let remove: Vec<_> = (0..100).map(|i| format!("remove{i}")).collect();
    let args = json!({"ids": ids, "id": "m1", "confirm": true, "addLabelIds": add, "removeLabelIds": remove});
    for name in [
        "batchModifyMessageLabels",
        "batchDeleteMessages",
        "modifyMessageLabels",
        "modifyThreadLabels",
    ] {
        assert!(
            plan_mailbox_mutation(name, args.as_object().unwrap()).is_ok(),
            "{name}"
        );
    }
}
