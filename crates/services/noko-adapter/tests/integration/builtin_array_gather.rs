use noko_adapter::workflow_plugin::{
    BuiltinWorkflow,
    data::{
        batch,
        gather::{FanoutJoinSource, GatherBuiltinWorkflow, UnavailableJoins},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use noko_workflow::model::WorkflowId;
use serde_json::{Value, json};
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
struct Source(Value);
impl FanoutJoinSource for Source {
    fn join(
        &self,
        _: &WorkflowId,
        _: &PluginExecutionRequest,
        _: &str,
    ) -> Result<Value, AdapterError> {
        Ok(self.0.clone())
    }
}
#[tokio::test]
async fn provenance_is_host_owned_and_authored_join_must_match() {
    let config = json!({"items":[{"id":"a"}],"uniqueBy":"id","bindItems":true});
    let batch = batch(config.as_object().unwrap()).unwrap();
    let join = json!({"groupId":"g","allBranchesCompleted":true,"context":batch["receipt"],"branches":[{"index":0,"status":"completed","item":batch["items"][0]}]});
    let source = Source(join.clone());
    let fallback = Fallback;
    let workflow = GatherBuiltinWorkflow {
        joins: &source,
        fallback: &fallback,
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({"fanoutJoin":{"forged":true}}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let id = WorkflowId::new("flow").unwrap();
    let config = json!({"groupId":"g"});
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    assert_eq!(
        workflow
            .execute_for_workflow("noko/array-gather", &request, authored, &id)
            .await
            .unwrap()
            .output["items"],
        json!([{"id":"a"}])
    );
    let mismatch = json!({"groupId":"g","join":{"forged":true}});
    let authored = PluginAuthoredContext {
        version: None,
        config: mismatch.as_object(),
    };
    assert!(
        workflow
            .execute_for_workflow("noko/array-gather", &request, authored, &id)
            .await
            .is_err()
    );
    let unavailable = GatherBuiltinWorkflow {
        joins: &UnavailableJoins,
        fallback: &fallback,
    };
    let authored = PluginAuthoredContext {
        version: None,
        config: config.as_object(),
    };
    assert!(
        unavailable
            .execute_for_workflow("noko/array-gather", &request, authored, &id)
            .await
            .is_err()
    );
    assert!(
        workflow
            .execute("noko/array-gather", &request)
            .await
            .is_err()
    );
}
