use noko_adapter::{
    workflow_plugin::{BuiltinWorkflow, composition::OwnerRoot},
    write_intent::WriteIntentBuiltinWorkflow,
};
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
    run_for(root, config, input, "intent-test", "scope").await
}
async fn run_for(
    root: PathBuf,
    config: Value,
    input: Value,
    workflow: &str,
    scope: &str,
) -> Result<Value, AdapterError> {
    run_for_owner(root, config, input, workflow, scope, "owner-a").await
}
async fn run_for_owner(
    root: PathBuf,
    config: Value,
    input: Value,
    workflow: &str,
    scope: &str,
    owner: &str,
) -> Result<Value, AdapterError> {
    let workflow_id = WorkflowId::new(workflow).unwrap();
    let builtin = WriteIntentBuiltinWorkflow {
        owner_root: OwnerRoot::new(
            &root,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test(owner),
        )
        .unwrap(),
        root,
        store_id: "state".into(),
        scope: scope.into(),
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

#[tokio::test]
async fn workflow_and_owner_are_physically_isolated_from_legacy_store() {
    let root = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("noko-intent-isolation-{}", uuid::Uuid::new_v4()));
    let storage = json!({"rootDirectory":root,"storeId":"state","scope":"scope"});
    let stage = json!({"action":"stage","storage":storage,"key":"target","serializedJSON":"true","selectedReference":null});
    let a = run_for(
        root.clone(),
        stage.clone(),
        json!({}),
        "workflow-a",
        "scope",
    )
    .await
    .unwrap();
    let reference = a["reference"].clone();
    let load = json!({"action":"load","storage":storage,"reference":reference});
    assert!(
        run_for(root.clone(), load.clone(), json!({}), "workflow-b", "scope")
            .await
            .is_err()
    );
    let other_storage = json!({"rootDirectory":root,"storeId":"state","scope":"other"});
    let other_load = json!({"action":"load","storage":other_storage,"reference":reference});
    assert!(
        run_for(root.clone(), other_load, json!({}), "workflow-a", "other")
            .await
            .is_err()
    );
    let mut forged = load.clone();
    forged["storage"]["storeId"] = json!("forged");
    assert!(
        run_for(root.clone(), forged, json!({}), "workflow-a", "scope")
            .await
            .is_err()
    );
    let legacy = noko_memory::write_intent::WriteIntentStore::new(
        root.clone(),
        "state".into(),
        "scope".into(),
    );
    let legacy_ref = legacy.stage("old", "false", None).unwrap();
    let legacy_load = json!({"action":"load","storage":storage,"reference":legacy_ref});
    assert!(
        run_for(root.clone(), legacy_load, json!({}), "workflow-a", "scope")
            .await
            .is_err()
    );
    assert_eq!(
        run_for(root.clone(), load, json!({}), "workflow-a", "scope")
            .await
            .unwrap()["serializedJSON"],
        "true"
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn authenticated_owner_binding_keeps_authored_scope_and_isolates_data() {
    let root = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("noko-intent-owner-{}", uuid::Uuid::new_v4()));
    let storage = json!({"rootDirectory":root,"storeId":"state","scope":"workflow"});
    assert!(
        std::panic::catch_unwind(|| {
            noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("")
        })
        .is_err()
    );
    let stage = json!({"action":"stage","storage":storage,"key":"target","serializedJSON":"true","selectedReference":null});
    let result = run_for_owner(
        root.clone(),
        stage.clone(),
        json!({}),
        "flow",
        "workflow",
        "owner-a",
    )
    .await
    .unwrap();
    let load = json!({"action":"load","storage":storage,"reference":result["reference"]});
    assert!(
        run_for_owner(
            root.clone(),
            load.clone(),
            json!({}),
            "flow",
            "workflow",
            "owner-b"
        )
        .await
        .is_err()
    );
    assert_eq!(
        run_for_owner(root.clone(), load, json!({}), "flow", "workflow", "owner-a")
            .await
            .unwrap()["serializedJSON"],
        "true"
    );
    std::fs::remove_dir_all(root).unwrap();
}
