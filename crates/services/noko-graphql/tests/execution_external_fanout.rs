#![cfg(unix)]

use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
};

use async_graphql::{EmptySubscription, Request, Schema};
use noko_clock::SystemClock;
use noko_graphql::{
    Scope,
    execution::{
        ExecutionFactory, ExecutionMutation, ExecutionPrincipal, ExecutionQuery,
        ExecutionRejection, ExternalCalleePreflight, SqliteExecutionProvider, TrustedWorkflow,
    },
};
use noko_runner::{
    dispatch::driver::DispatchDriver, runner::fanout::external::ExternalCalleeResolver,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::WorkflowDefinition,
    validate::{NodePayloads, PluginCatalog, ValidatedWorkflow},
};

struct Factory;
impl ExecutionFactory for Factory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        Ok(TrustedWorkflow {
            name: "parent".into(),
            definition: WorkflowDefinition::materialize(serde_json::from_value(serde_json::json!({
                "id":"parent",
                "nodes":[{"id":"source","kind":"projection"},{"id":"join","kind":"projection"}],
                "transitions":[{"fromStepId":"source","target":{"kind":"fanout","targetStepId":"worker","joinStepId":"join","externalWorkflowId":"worker","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":"collect-all","concurrency":1}}}]
            })).unwrap()).unwrap(),
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            actions: vec![],
            max_loop_iterations: 0,
        })
    }

    fn driver(
        &self,
        _: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        panic!("a rejected preflight must not construct a driver")
    }
}

#[derive(Default)]
struct RejectingPreflight(Mutex<Vec<(String, String, bool)>>);
impl ExternalCalleePreflight for RejectingPreflight {
    fn prepare<'a>(
        &'a self,
        principal: &'a ExecutionPrincipal,
        workflow: &'a WorkflowDefinition,
        resume: bool,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<Option<Arc<dyn ExternalCalleeResolver>>, ExecutionRejection>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.lock().unwrap().push((
                principal.id().into(),
                workflow.authored().id.as_str().into(),
                resume,
            ));
            Err(ExecutionRejection {
                code: "external_callee_unauthorized".into(),
                message: "external_callee_unauthorized".into(),
            })
        })
    }
}

#[tokio::test]
async fn external_fanout_preflight_receives_principal_and_rejects_before_driver() {
    let root =
        std::env::temp_dir().join(format!("noko-external-preflight-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let preflight = Arc::new(RejectingPreflight::default());
    let provider = Arc::new(
        SqliteExecutionProvider::new(store, Arc::new(Factory), Arc::new(SystemClock))
            .with_external_callee_preflight(preflight.clone()),
    );
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider),
        EmptySubscription,
    )
    .finish();
    let principal = ExecutionPrincipal::for_test("foreign", Scope::Operate, false);
    let response = api.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"parent\"}) { sessionId status } }").data(principal)).await;
    assert_eq!(response.errors.len(), 1);
    assert_eq!(response.errors[0].message, "external_callee_unauthorized");
    assert_eq!(
        *preflight.0.lock().unwrap(),
        vec![("foreign".into(), "parent".into(), false)]
    );
    std::fs::remove_dir_all(root).unwrap();
}
