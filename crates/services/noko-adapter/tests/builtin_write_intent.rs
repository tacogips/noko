use noko_adapter::{workflow_plugin::BuiltinWorkflow, write_intent::WriteIntentBuiltinWorkflow};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
use std::path::PathBuf;
use tokio_util::sync::CancellationToken;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected".into())) })
    }
}
async fn run(root: PathBuf, config: Value, input: Value) -> Result<Value, AdapterError> {
    let workflow_id = WorkflowId::new("intent-test").unwrap();
    let builtin = WriteIntentBuiltinWorkflow {
        root,
        store_id: "state".into(),
        scope: "scope".into(),
        workflow_id: workflow_id.clone(),
        fallback: &Fallback,
    };
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let context = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    Ok(builtin
        .execute_for_workflow("noko/write-intent-store", &request, context, &workflow_id)
        .await?
        .output)
}
#[tokio::test]
async fn preserves_literal_and_requires_release_and_grant() {
    let root = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("noko-intent-{}", uuid::Uuid::new_v4()));
    let storage = json!({"rootDirectory":root,"storeId":"state","scope":"scope"});
    let literal = r#"{"text":"{{literal}}"}"#;
    let staged = run(root.clone(), json!({"action":"stage","storage":storage,"key":"target","serializedJSON":"{{request.payload}}","selectedReference":null}), json!({"request":{"payload":literal}})).await.unwrap();
    let reference = staged["reference"].clone();
    let loaded = run(
        root.clone(),
        json!({"action":"load","storage":storage,"reference":reference}),
        json!({}),
    )
    .await
    .unwrap();
    assert_eq!(loaded["serializedJSON"], literal);
    assert!(
        run(
            root.clone(),
            json!({"action":"clear","storage":storage,"released":false}),
            json!({})
        )
        .await
        .is_err()
    );
    let mut foreign = storage.clone();
    foreign["rootDirectory"] = json!("/wrong");
    assert!(
        run(
            root.clone(),
            json!({"action":"load","storage":foreign,"reference":reference}),
            json!({})
        )
        .await
        .is_err()
    );
    run(
        root.clone(),
        json!({"action":"clear","storage":storage,"released":true}),
        json!({}),
    )
    .await
    .unwrap();
    let loaded = run(
        root.clone(),
        json!({"action":"load","storage":storage,"reference":reference}),
        json!({}),
    )
    .await
    .unwrap();
    assert_eq!(loaded["found"], false);
    std::fs::remove_dir_all(root).unwrap();
}

#[path = "builtin_write_intent/validated.rs"]
mod validated;
