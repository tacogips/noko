use noko_adapter::workflow_plugin::{
    BuiltinWorkflow,
    data::{DataBuiltinWorkflow, DataConfig, DataConfigProvider},
};
use noko_session::{AdapterError, AdapterFuture, NodeOutcome, PluginExecutionRequest};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}
struct Provider;
impl DataConfigProvider for Provider {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        Err(AdapterError("unexpected provider".into()))
    }
}
fn object(v: Value) -> Map<String, Value> {
    v.as_object().unwrap().clone()
}
async fn run(id: &str, config: Value, input: Value) -> Result<Value, AdapterError> {
    let runtime = DataBuiltinWorkflow {
        provider: &Provider,
        fallback: &Fallback,
    };
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    runtime
        .execute_configured(id, &request, Some(&object(config)))
        .await
        .map(|v| v.output)
}
#[tokio::test]
async fn transform_chain_and_literal_application_data() {
    let config = json!({"input":"{{input.items}}", "steps":[
        {"filter":{"path":"/active","equals":true}},
        {"map":{"id":"/id","text":"/text","missing":{"path":"/missing","default":"fallback"}}},
        {"unique":"/id"}, {"take":2}
    ],"jsonSchema":{"type":"object","required":["value"]}});
    let result = run("noko/json-transform", config, json!({"items":[{"active":false,"id":0,"text":"excluded"},{"active":true,"id":1,"text":"{{input.secret}}"},{"active":true,"id":1,"text":"duplicate"},{"active":true,"id":2,"text":"second"},{"active":true,"id":3,"text":"third"}],"secret":"unsafe"})).await.unwrap();
    assert_eq!(
        result,
        json!({"value":[{"id":1,"text":"{{input.secret}}","missing":"fallback"},{"id":2,"text":"second","missing":"fallback"}]})
    );
}
#[tokio::test]
async fn projection_handles_missing_null_and_nested_fields() {
    let config = json!({"input":{"nested":{"a":1},"null":null,"empty":[],"by":{"one":{"v":2}}},"steps":[{"project":{"a":{"from":"/nested","fields":{"x":"/a","missing":"/x"}},"n":"/null","absent":"/absent","has":{"nonEmpty":"/empty"},"mapped":{"from":"/by","mapValues":{"v":"/v"}}}}]});
    assert_eq!(
        run("noko/json-transform", config, json!({})).await.unwrap(),
        json!({"value":{"a":{"x":1},"n":null,"has":false,"mapped":{"one":{"v":2}}}})
    );
}
#[tokio::test]
async fn rejects_invalid_program_pointers_limits_and_schema() {
    for config in [
        json!({"input":{},"steps":[{"pick":"/missing/~2"}]}),
        json!({"input":{},"steps":[{"project":{"a":{"from":"/x","fields":{},"extra":1}}}]}),
        json!({"input":[],"steps":[{"take":10001}]}),
        json!({"input":{},"steps":[],"jsonSchema":{"type":"object","required":["missing"]}}),
        json!({"input":[],"steps":vec![json!({"take":1});33]}),
    ] {
        assert!(run("noko/json-transform", config, json!({})).await.is_err());
    }
}
#[tokio::test]
async fn selection_is_stable_and_validates_excluded_rows() {
    let config = json!({"items":[{"status":"yes","name":"b","i":1},{"status":"yes","name":"a","i":2},{"status":"yes","name":"a","i":3},{"status":"no","name":"z"}],"whereAll":[{"path":"/status","equals":"yes"}],"sortBy":[{"path":"/name"}],"limit":2});
    assert_eq!(
        run("noko/array-select", config, json!({})).await.unwrap(),
        json!({"items":[{"status":"yes","name":"a","i":2},{"status":"yes","name":"a","i":3}],"matchedCount":3,"inputCount":4})
    );
    let invalid = json!({"items":[{"status":"no"}],"whereAll":[{"path":"/status","equals":"yes"}],"sortBy":[{"path":"/name"}]});
    assert!(run("noko/array-select", invalid, json!({})).await.is_err());
    assert!(
        run(
            "noko/array-select",
            json!({"items":[],"sortBy":[{"path":"/x","rank":["a","a"]}]}),
            json!({})
        )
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
async fn configured_operations_reach_real_adapter() {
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
        operation_id: "test".into(),
        input: json!({"items":[{"id":"x"}]}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    for (name, config, expected) in [
        (
            "noko/json-transform",
            json!({"input":"{{input.items}}","steps":[{"pick":"/0/id"}]}),
            json!({"value":"x"}),
        ),
        (
            "noko/array-select",
            json!({"items":"{{input.items}}"}),
            json!({"items":[{"id":"x"}],"matchedCount":1,"inputCount":1}),
        ),
    ] {
        let target = AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new(name).unwrap(),
        };
        assert_eq!(adapter.resolve(&target).unwrap().target, target);
        assert_eq!(
            adapter
                .execute_configured(&target, &request, Some(&object(config)))
                .await
                .unwrap()
                .output,
            expected
        );
    }
}
#[tokio::test]
async fn amplification_and_bad_options_fail_closed() {
    let input = json!({"blob":"x".repeat(3_000_000)});
    let config = json!({"input":[input],"steps":[{"map":{"a":"/blob","b":"/blob","c":"/blob"}}]});
    assert!(run("noko/json-transform", config, json!({})).await.is_err());
    for config in [
        json!({"items":[],"whereAll":[{"path":"/x/~","equals":"a"}]}),
        json!({"items":[],"limit":10001}),
        json!({"items":[],"sortBy":vec![json!({"path":"/x"});17]}),
        json!({"items":[{"x":null}],"sortBy":[{"path":"/x","default":"fallback"}]}),
    ] {
        assert!(run("noko/array-select", config, json!({})).await.is_err());
    }
}

#[tokio::test]
async fn transform_intermediate_and_envelope_limits_are_separate() {
    for (size, shrink, succeeds) in [
        (4_100_000, true, true),
        (4_200_000, true, false),
        (4_100_000, false, false),
    ] {
        let steps = if shrink {
            json!([{ "map": {"a":"/blob", "b":"/blob"} }, {"take":0}])
        } else {
            json!([{ "map": {"a":"/blob", "b":"/blob"} }])
        };
        let result = run(
            "noko/json-transform",
            json!({"input":[{"blob":"x".repeat(size)}],"steps":steps}),
            json!({}),
        )
        .await;
        if succeeds {
            assert_eq!(result.unwrap(), json!({"value":[]}));
        } else {
            assert!(result.is_err());
        }
    }
}

#[tokio::test]
async fn numeric_filter_and_unique_preserve_precision() {
    let filter: Value = serde_json::from_str(
        r#"{"input":[{"k":1.0},{"k":2}],"steps":[{"filter":{"path":"/k","equals":1}}]}"#,
    )
    .unwrap();
    assert_eq!(
        run("noko/json-transform", filter, json!({})).await.unwrap(),
        json!({"value":[{"k":1.0}]})
    );
    let unique: Value = serde_json::from_str(r#"{"input":[{"k":1.0,"id":"first"},{"k":1,"id":"duplicate"},{"k":9007199254740993,"id":"large"},{"k":9007199254740992,"id":"other"}],"steps":[{"unique":"/k"}]}"#).unwrap();
    assert_eq!(
        run("noko/json-transform", unique, json!({})).await.unwrap(),
        json!({"value":[{"k":1.0,"id":"first"},{"k":9007199254740993_i64,"id":"large"},{"k":9007199254740992_i64,"id":"other"}]})
    );
    let precise: Value = serde_json::from_str(r#"{"input":[{"k":9007199254740993},{"k":9007199254740992}],"steps":[{"filter":{"path":"/k","equals":9007199254740993}}]}"#).unwrap();
    assert_eq!(
        run("noko/json-transform", precise, json!({}))
            .await
            .unwrap(),
        json!({"value":[{"k":9007199254740993_i64}]})
    );
    assert!(
        run(
            "noko/json-transform",
            json!({"input":[{"k":1.5}],"steps":[{"unique":"/k"}]}),
            json!({})
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn select_integral_json_limit_and_invalid_numbers() {
    let config: Value = serde_json::from_str(r#"{"items":[1,2],"limit":1.0}"#).unwrap();
    assert_eq!(
        run("noko/array-select", config, json!({})).await.unwrap(),
        json!({"items":[1],"matchedCount":2,"inputCount":2})
    );
    for limit in ["1.5", "-1", "10001", "9223372036854775808"] {
        let config: Value =
            serde_json::from_str(&format!(r#"{{"items":[],"limit":{limit}}}"#)).unwrap();
        assert!(
            run("noko/array-select", config, json!({})).await.is_err(),
            "{limit}"
        );
    }
}

#[tokio::test]
async fn transform_unicode_filter_nested_keys_and_pointer() {
    let config = json!({"input":[{"café":{"é":["é"]},"id":1},{"café":{"é":["e"]},"id":2}],"steps":[{"filter":{"path":"/cafe\u{301}","equals":{"e\u{301}":["e\u{301}"]}}}]});
    assert_eq!(
        run("noko/json-transform", config, json!({})).await.unwrap(),
        json!({"value":[{"café":{"é":["é"]},"id":1}]})
    );
}

#[tokio::test]
async fn transform_unicode_unique_retains_first_spelling() {
    let config = json!({"input":[{"k":"é","id":1},{"k":"e\u{301}","id":2},{"k":"e","id":3}],"steps":[{"unique":"/k"}]});
    assert_eq!(
        run("noko/json-transform", config, json!({})).await.unwrap(),
        json!({"value":[{"k":"é","id":1},{"k":"e","id":3}]})
    );
}

#[tokio::test]
async fn select_conditions_remain_byte_exact() {
    let config =
        json!({"items":[{"k":"é"},{"k":"e\u{301}"}],"whereAll":[{"path":"/k","equals":"é"}]});
    assert_eq!(
        run("noko/array-select", config, json!({})).await.unwrap(),
        json!({"items":[{"k":"é"}],"matchedCount":1,"inputCount":2})
    );
}

#[tokio::test]
async fn transform_object_filter_matches_each_canonical_key_once() {
    let config = json!({"input":[
        {"k":{"é":[{"ñ":"é"}],"same":1},"id":"first"},
        {"k":{"é":[{"ñ":"é"}],"same":2},"id":"different"},
        {"k":{"e\u{301}":[{"n\u{303}":"e\u{301}"}],"same":1},"id":"equivalent"}
    ],"steps":[{"filter":{"path":"/k","equals":{"e\u{301}":[{"n\u{303}":"e\u{301}"}],"same":1}}}]});
    assert_eq!(
        run("noko/json-transform", config, json!({})).await.unwrap(),
        json!({"value":[
            {"k":{"é":[{"ñ":"é"}],"same":1},"id":"first"},
            {"k":{"e\u{301}":[{"n\u{303}":"e\u{301}"}],"same":1},"id":"equivalent"}
        ]})
    );
}

#[tokio::test]
async fn transform_rejects_ambiguous_canonical_keys_on_either_side() {
    for config in [
        json!({"input":[{"k":{"é":1,"e\u{301}":1}}],"steps":[{"filter":{"path":"/k","equals":{"é":1,"x":1}}}]}),
        json!({"input":[{"k":{"é":1,"x":1}}],"steps":[{"filter":{"path":"/k","equals":{"é":1,"e\u{301}":1}}}]}),
        json!({"input":[{"k":{"outer":[{"é":1,"e\u{301}":1}]}}],"steps":[{"take":0}]}),
    ] {
        assert!(run("noko/json-transform", config, json!({})).await.is_err());
    }
}

#[tokio::test]
async fn transform_repeated_object_comparisons_are_bounded() {
    let item = json!({"k":{"é":"x".repeat(2000)}});
    let config = json!({"input":vec![item; 3000],"steps":[{"filter":{"path":"/k","equals":{"e\u{301}":"x".repeat(2000)}}}]});
    assert!(run("noko/json-transform", config, json!({})).await.is_err());
}
