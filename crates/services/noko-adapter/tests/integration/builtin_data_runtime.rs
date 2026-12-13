use noko_adapter::workflow_plugin::{
    BuiltinWorkflow,
    data::{DataBuiltinWorkflow, DataConfig, DataConfigProvider, compose, route},
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, PluginExecutionRequest};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

fn object(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

#[test]
fn route_checks_declared_cases_and_output_envelope() {
    let config = object(json!({"value":"ok", "cases":["ok", "no"], "payload":{"answer":42}}));
    assert_eq!(
        route(&config).unwrap(),
        json!({"when":{"ok":true},"payload":{"answer":42}})
    );
    for bad in [
        json!({"value":"x","cases":["ok"],"payload":{}}),
        json!({"value":"ok","cases":["ok","ok"],"payload":{}}),
        json!({"value":"bad name","cases":["bad name"],"payload":{}}),
        json!({"value":"ok","cases":["ok"],"payload":{"when":{},"payload":{}}}),
        json!({"value":"ok","cases":["ok"],"payload":{},"extra":true}),
    ] {
        assert!(route(&object(bad)).is_err());
    }
}

#[test]
fn compose_validates_schema_and_preserves_application_strings() {
    let payload = json!({"message":"{{ input }}", "n":2});
    let config = object(
        json!({"payload":payload, "jsonSchema":{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}}),
    );
    assert_eq!(compose(&config).unwrap(), payload);
    assert!(
        compose(&object(
            json!({"payload":{},"jsonSchema":{"type":"object","required":["n"]}})
        ))
        .is_err()
    );
    assert!(compose(&object(json!({"payload":{},"jsonSchema":{"not":{}}}))).is_err());
    assert!(compose(&object(json!({"payload":{"huge":"x".repeat(8_000_000)}}))).is_err());
}

struct Provider;
impl DataConfigProvider for Provider {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        Ok(DataConfig {
            version: None,
            config: object(json!({"payload":{"trusted":true}})),
        })
    }
}
struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async {
            Ok(NodeOutcome {
                output: json!("fallback"),
            })
        })
    }
}
#[tokio::test]
async fn provider_controls_configuration_and_other_families_delegate() {
    let runtime = DataBuiltinWorkflow {
        provider: &Provider,
        fallback: &Fallback,
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({"payload":{"untrusted":true}}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert_eq!(
        runtime
            .execute("noko/json-compose", &request)
            .await
            .unwrap()
            .output,
        json!({"trusted":true})
    );
    assert_eq!(
        runtime
            .execute("noko/other", &request)
            .await
            .unwrap()
            .output,
        json!("fallback")
    );
    request.cancel.cancel();
    assert!(
        runtime
            .execute("noko/json-compose", &request)
            .await
            .is_err()
    );
}

struct Commands;
impl noko_adapter::workflow_plugin::WorkflowCommand for Commands {
    fn arguments(
        &self,
        _: &noko_workflow::plugin::AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unused".into()))
    }
    fn output(
        &self,
        _: &noko_workflow::plugin::AuthorizedPluginTarget,
        _: &[u8],
    ) -> Result<Value, AdapterError> {
        Err(AdapterError("unused".into()))
    }
}

#[tokio::test]
async fn authorized_builtin_reaches_real_adapter() {
    use noko_adapter::workflow_plugin::WorkflowPluginAdapter;
    use noko_plugin::{
        invocation::{PluginInvocationRegistry, ScopeSet},
        launcher::PluginLaunchHost,
        lifecycle::PluginAdmission,
        manifest::Platform,
    };
    use noko_session::{PluginExecutor, PluginResolver};
    use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: "/unused".into(),
        owner_home: "/unused".into(),
        worker_executable: "/unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let builtin = DataBuiltinWorkflow {
        provider: &Provider,
        fallback: &Fallback,
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Commands,
        builtins: &builtin,
        caller_ceiling: ScopeSet::default(),
        timeout: std::time::Duration::from_secs(1),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/json-compose").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({"untrusted":true}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert_eq!(adapter.resolve(&target).unwrap().target, target);
    assert_eq!(
        adapter.execute(&target, &request).await.unwrap().output,
        json!({"trusted":true})
    );
}

#[test]
fn unbound_batch_enforces_limits_and_preserves_order() {
    use noko_adapter::workflow_plugin::data::batch;
    let config = object(
        json!({"items":[{"id":"a"},{"id":"b"},{"id":"c"}],"size":2,"uniqueBy":"id","context":{"request":1}}),
    );
    assert_eq!(
        batch(&config).unwrap(),
        json!({"items":[[{"id":"a"},{"id":"b"}],[{"id":"c"}]],"itemCount":3,"batchCount":2,"context":{"request":1}})
    );
    assert_eq!(
        batch(&object(json!({"items":[1,2,3],"size":3,"maxBatchBytes":5}))).unwrap()["items"],
        json!([[1, 2], [3]])
    );
    let empty_bound = batch(&object(
        json!({"items":[],"bindItems":true,"uniqueBy":"id"}),
    ))
    .unwrap();
    assert_eq!(empty_bound["items"], json!([]));
    assert_eq!(empty_bound["receipt"]["batchDigests"], json!([]));
    assert!(
        batch(&object(
            json!({"items":["x".repeat(4_000_000)], "context":"y".repeat(4_000_000)})
        ))
        .is_err()
    );
    for bad in [
        json!({"items":[{"id":"x"},{"id":"x"}],"uniqueBy":"id"}),
        json!({"items":[1],"maxBatchBytes":2}),
        json!({"items":[],"minItems":1}),
        json!({"items":[],"size":0}),
        json!({"items":[],"bindItems":true}),
        json!({"items":[],"jsonSchema":{"type":"object","required":["missing"]}}),
    ] {
        assert!(batch(&object(bad.clone())).is_err(), "accepted {bad}");
    }
}

#[tokio::test]
async fn authorized_configured_data_uses_authored_templates_once() {
    use noko_adapter::workflow_plugin::WorkflowPluginAdapter;
    use noko_plugin::{
        invocation::{PluginInvocationRegistry, ScopeSet},
        launcher::PluginLaunchHost,
        lifecycle::PluginAdmission,
        manifest::Platform,
    };
    use noko_session::{PluginExecutor, PluginResolver};
    use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};

    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let host = PluginLaunchHost {
        app_root: "/unused".into(),
        owner_home: "/unused".into(),
        worker_executable: "/unused".into(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let builtin = DataBuiltinWorkflow {
        provider: &Provider,
        fallback: &Fallback,
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Commands,
        builtins: &builtin,
        caller_ceiling: ScopeSet::default(),
        timeout: std::time::Duration::from_secs(1),
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({"config":{"payload":{"hostile":true}}, "choice":"ok", "items":[1,2,3],
            "message":"{{secret}}", "secret":"exposed", "_rielaInput":1, "upstream":2, "runtime":3}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    for (id, config, expected) in [
        (
            "json-route",
            json!({"value":"{{input.choice}}","cases":["ok"],"payload":{"message":"{{input.message}}"}}),
            json!({"when":{"ok":true},"payload":{"message":"{{secret}}"}}),
        ),
        (
            "json-compose",
            json!({"payload":{"message":"{{message}}","items":"{{input.items}}"}}),
            json!({"message":"{{secret}}","items":[1,2,3]}),
        ),
        (
            "array-batch",
            json!({"items":"{{input.items}}","size":2}),
            json!({"items":[[1,2],[3]],"itemCount":3,"batchCount":2}),
        ),
    ] {
        let target = AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new(format!("noko/{id}")).unwrap(),
        };
        assert_eq!(adapter.resolve(&target).unwrap().target, target);
        let config = object(config);
        assert_eq!(
            adapter
                .execute_configured(&target, &request, Some(&config))
                .await
                .unwrap()
                .output,
            expected
        );
    }
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/json-compose").unwrap(),
    };
    use noko_session::PluginAuthoredContext;
    let valid_config = object(json!({"payload":{"ok":true}}));
    for config in [None, Some(&valid_config)] {
        assert!(
            adapter
                .execute_authored(
                    &target,
                    &request,
                    PluginAuthoredContext {
                        version: Some("2"),
                        config
                    }
                )
                .await
                .is_err()
        );
    }
    assert_eq!(
        adapter
            .execute_authored(
                &target,
                &request,
                PluginAuthoredContext {
                    version: Some("1"),
                    config: Some(&valid_config)
                }
            )
            .await
            .unwrap()
            .output,
        json!({"ok":true})
    );
    let large_request = PluginExecutionRequest {
        operation_id: "large".into(),
        input: json!({"blob":"x".repeat(3_000_000), "runtime":"x".repeat(8_000_000)}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let repeated =
        object(json!({"payload":{"a":"{{input.blob}}","b":"{{input.blob}}","c":"{{input.blob}}"}}));
    assert!(
        adapter
            .execute_configured(&target, &large_request, Some(&repeated))
            .await
            .is_err()
    );
    let filtered = object(json!({"payload":"{{input}}"}));
    assert_eq!(
        adapter
            .execute_configured(&target, &large_request, Some(&filtered))
            .await
            .unwrap()
            .output["blob"]
            .as_str()
            .unwrap()
            .len(),
        3_000_000
    );
    let whole = object(json!({"payload":"{{input}}"}));
    let result = adapter
        .execute_configured(&target, &request, Some(&whole))
        .await
        .unwrap()
        .output;
    assert_eq!(
        result,
        json!({"config":{"payload":{"hostile":true}},"choice":"ok","items":[1,2,3],"message":"{{secret}}","secret":"exposed"})
    );
    let projected = object(json!({"payload":{"runtime":"{{input.runtime}}"},
        "jsonSchema":{"type":"object","properties":{"runtime":{"const":3}}}}));
    assert_eq!(
        adapter
            .execute_configured(&target, &request, Some(&projected))
            .await
            .unwrap()
            .output,
        json!({"runtime":3})
    );
    let literal_schema = object(json!({
        "payload":{"message":"{{input.message}}"},
        "jsonSchema":{"type":"object","required":["message"],"properties":{"message":{"const":"{{secret}}"}}}
    }));
    assert_eq!(
        adapter
            .execute_configured(&target, &request, Some(&literal_schema))
            .await
            .unwrap()
            .output,
        json!({"message":"{{secret}}"})
    );
    let invalid = object(json!({"payload":{"message":"prefix {{input.choice}}"}}));
    assert!(
        adapter
            .execute_configured(&target, &request, Some(&invalid))
            .await
            .is_err()
    );
    assert_eq!(
        adapter.execute(&target, &request).await.unwrap().output,
        json!({"trusted":true})
    );
}
