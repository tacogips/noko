use noko_adapter::workflow_plugin::{BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
    PluginExecutor, PluginResolver,
};
use noko_workflow::{
    model::{PluginId, WorkflowId},
    plugin::AuthorizedPluginTarget,
};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

struct PrivateRoot(std::path::PathBuf);
impl PrivateRoot {
    fn new() -> Self {
        use std::os::unix::fs::DirBuilderExt;
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "noko-record-manifest-{}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .unwrap();
        Self(path)
    }
}
impl Drop for PrivateRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected fallback".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        Err(AdapterError("unused".into()))
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        Err(AdapterError("unused".into()))
    }
}

async fn execute(
    config: Value,
    input: Value,
    version: Option<&str>,
    workflow: bool,
) -> Result<Value, AdapterError> {
    let admission =
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap();
    let registry = PluginInvocationRegistry::new();
    let root = PrivateRoot::new();
    let host = PluginLaunchHost {
        app_root: root.0.clone(),
        owner_home: root.0.clone(),
        worker_executable: root.0.clone(),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    };
    let adapter = WorkflowPluginAdapter {
        stores: &[],
        admission: &admission,
        registry: &registry,
        host: &host,
        bindings: &[],
        commands: &Ports,
        builtins: &Ports,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(10),
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/record-manifest").unwrap(),
    };
    adapter.resolve(&target).unwrap();
    let request = PluginExecutionRequest {
        operation_id: "test".into(),
        input,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let authored = PluginAuthoredContext {
        version,
        config: config.as_object(),
    };
    let output = if workflow {
        adapter
            .execute_for_workflow(
                &target,
                &request,
                authored,
                &WorkflowId::new("test").unwrap(),
            )
            .await?
    } else {
        adapter
            .execute_authored(&target, &request, authored)
            .await?
    };
    Ok(output.output)
}

#[tokio::test]
async fn authored_partition_preserves_opaque_values_and_exact_versions() {
    let entries = json!([
        {"key":"ready", "version":"one", "value":{}},
        {"key":"{{literal}}", "version":"two", "value":{"cursor":"{{frozen}}"}},
        {"key":"done", "version":"one", "value":null}
    ]);
    let output = execute(
        json!({"action":"partition", "value":"{{request}}"}),
        json!({"request":{
            "entries":entries, "availableKeys":["ready"],
            "acknowledged":[{"key":"{{literal}}", "version":"one"},{"key":"done","version":"one"}]
        }}),
        Some("1"),
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["available"], json!([entries[0]]));
    assert_eq!(output["payload"]["pending"], json!([entries[1]]));
    assert_eq!(
        output["payload"]["acknowledgedMissing"],
        json!([entries[2]])
    );
    assert_eq!(output["payload"]["needsRecovery"], true);
}

#[tokio::test]
async fn merge_recover_and_admit_validate_atomic_partitions() {
    let entries =
        json!([{"key":"a","version":"1","value":null},{"key":"b","version":"1","value":null}]);
    let merged = execute(json!({"action":"merge","value":{"entries":entries,"current":[{"key":"b","version":"2","value":null}],"retainKeys":["a","b"]}}), json!({}), None, false).await.unwrap();
    assert_eq!(merged["payload"]["retainedKeys"], json!(["a"]));
    assert_eq!(merged["payload"]["entries"][0]["version"], "2");
    let value = json!({"entries":entries,"requestedKeys":["b"],"returnedKeys":[],"pendingKeys":["b"],"availableKeys":["a"],"context":{"cursor":"x"},"expectedContext":{"cursor":"x"}});
    let output = execute(
        json!({"action":"recover","value":value}),
        json!({}),
        None,
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["retainedPending"], json!([entries[1]]));
    assert_eq!(output["payload"]["hasProgress"], false);
    let mut bad = value;
    bad["expectedContext"] = json!({"cursor":"y"});
    assert!(
        execute(
            json!({"action":"recover","value":bad}),
            json!({}),
            None,
            true
        )
        .await
        .is_err()
    );
    let output = execute(json!({"action":"admit","value":{"entries":entries,"available":[{"key":"a","version":"1","payload":{"x":1}},{"key":"b","version":"1","payload":{"x":2}}],"maximumItems":1,"priority":[entries[1]]}}), json!({}), None, false).await.unwrap();
    assert_eq!(output["payload"]["admitted"], json!([entries[1]]));
    assert_eq!(output["payload"]["deferred"], json!([entries[0]]));
    assert!(execute(json!({"action":"merge","value":{"entries":entries,"current":[],"retainKeys":["missing"]}}), json!({}), Some("2"), false).await.is_err());
}

#[tokio::test]
async fn authored_postprocess_preserves_result_on_shaping_failure() {
    let value =
        json!({"entries":[{"key":"a","version":"1","value":"{{opaque}}"}],"availableKeys":[]});
    let run =
        |steps: Value| json!({"action":"partition","value":"{{request}}","postprocess":steps});
    let output = execute(
        run(json!([{"pick":"/pending"}])),
        json!({"request":value}),
        None,
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["processed"], value["entries"]);
    assert_eq!(output["when"]["postprocessPassed"], true);
    let output = execute(
        run(json!([{"pick":"/missing"}])),
        json!({"request":value}),
        None,
        true,
    )
    .await
    .unwrap();
    assert_eq!(output["payload"]["pending"], value["entries"]);
    assert_eq!(output["payload"]["postprocess"]["retryProvider"], false);
    assert_eq!(output["when"]["postprocessFailed"], true);
    assert!(
        execute(
            run(json!([{"unknown":true}])),
            json!({"request":value}),
            None,
            true
        )
        .await
        .is_err()
    );
}
