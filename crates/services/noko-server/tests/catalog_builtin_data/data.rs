use super::*;

// Preserve catalog resolution while deliberately exercising the ownerless driver path.
struct OwnerlessFactory(std::sync::Arc<dyn noko_graphql::execution::ExecutionFactory>);

impl noko_graphql::execution::ExecutionFactory for OwnerlessFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<noko_graphql::execution::TrustedWorkflow, noko_graphql::execution::ExecutionRejection>
    {
        self.0.resolve(name, instance)
    }

    fn driver(
        &self,
        workflow: &noko_workflow::validate::ValidatedWorkflow,
        payloads: &noko_workflow::validate::NodePayloads,
    ) -> Result<
        noko_runner::dispatch::driver::DispatchDriver,
        noko_graphql::execution::ExecutionRejection,
    > {
        self.0.driver(workflow, payloads)
    }
}

#[tokio::test]
async fn ownerless_catalog_binding_rejects_stateful_builtins() {
    use noko_graphql::{
        Scope,
        execution::{
            ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider, SqliteExecutionProvider,
        },
    };
    use std::sync::Arc;

    for id in [
        "noko/kv-get",
        "noko/cache-get",
        "noko/memory-load",
        "noko/write-intent-store",
    ] {
        let f = CatalogFixture::new().allowed_plugins(&[id]);
        workflow(&f, "fixture", id, json!({}));
        let factory = Arc::new(OwnerlessFactory(
            f.factory("fixture", Default::default()).unwrap(),
        ));
        let provider = SqliteExecutionProvider::new(
            f.store.clone(),
            factory,
            Arc::new(noko_clock::SystemClock),
        )
        .with_local_routes();
        let principal = ExecutionPrincipal {
            id: "fixture-owner".into(),
            locally_trusted: true,
            scope: Scope::Operate,
        };
        let result = provider
            .execute_workflow(
                &principal,
                ExecuteWorkflowInput {
                    workflow_name: "fixture".into(),
                    runtime_variables: None,
                    instance_identity: None,
                    node_patch: None,
                    max_steps: None,
                    max_concurrency: None,
                    max_loop_iterations: None,
                    disable_default_loop_guard: None,
                    default_timeout_ms: None,
                    bot_id: None,
                    stall_recovery: None,
                },
            )
            .await;
        assert!(result.is_err(), "{id} unexpectedly succeeded");
        let reasons = f.last_session_failure_reasons();
        assert!(
            reasons
                .iter()
                .any(|reason| reason.contains("authenticated owner required")),
            "{id}: {reasons:?}"
        );
    }
}

#[tokio::test]
async fn array_batch_catalog() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/array-batch"]);
    let out = run(
        &mut f,
        "fixture",
        "noko/array-batch",
        json!({"items":"{{input.items}}","size":2,"maxBatchBytes":64}),
        json!({"items":[1,2,3]}),
    )
    .await;
    assert_eq!(
        out,
        json!({"items":[[1,2],[3]],"itemCount":3,"batchCount":2})
    );
}

#[tokio::test]
async fn array_select_catalog() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/array-select"]);
    let out = run(&mut f, "fixture", "noko/array-select", json!({"items":"{{input.items}}","whereAll":[{"path":"/active","equals":"yes"}],"sortBy":[{"path":"/id"}],"limit":1}), json!({"items":[{"id":"b","active":"yes"},{"id":"a","active":"yes"},{"id":"c","active":"no"}]})).await;
    assert_eq!(
        out,
        json!({"items":[{"id":"a","active":"yes"}],"matchedCount":2,"inputCount":3})
    );
}

#[tokio::test]
async fn json_route_catalog() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/json-route"]);
    let out = run(&mut f, "fixture", "noko/json-route", json!({"value":"{{input.choice}}","cases":["yes","no"],"payload":{"message":"{{input.message}}"}}), json!({"choice":"yes","message":"synthetic"})).await;
    assert_eq!(out, json!({"message":"synthetic"}));
}

#[tokio::test]
async fn json_transform_catalog() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/json-transform"]);
    let out = run(
        &mut f,
        "fixture",
        "noko/json-transform",
        json!({"input":"{{input.items}}","steps":[{"map":{"id":"/id"}},{"take":2}]}),
        json!({"items":[{"id":1},{"id":2},{"id":3}]}),
    )
    .await;
    assert_eq!(out, json!({"value":[{"id":1},{"id":2}]}));
}

#[tokio::test]
async fn data_ceiling_denies_each_builtin() {
    for id in [
        "noko/array-batch",
        "noko/array-select",
        "noko/json-route",
        "noko/json-transform",
    ] {
        let mut f = CatalogFixture::new().allowed_plugins(&["noko/kv-get"]);
        workflow(&f, "fixture", id, json!({}));
        let before = row_counts(&f);
        let error = match f.launch("fixture", Default::default()).await {
            Ok(_) => panic!("{id} unexpectedly admitted"),
            Err(error) => error,
        };
        assert_eq!(error.code, "INVALID_EXECUTION", "{id}: {error:?}");
        assert_eq!(error.message, "Workflow failed validation");
        assert_eq!(
            row_counts(&f),
            before,
            "{id} persisted a session or execution"
        );
    }
}
