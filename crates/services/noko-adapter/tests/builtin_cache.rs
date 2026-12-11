use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    path::Path,
    pin::Pin,
    sync::Arc,
    time::Duration,
};

use chrono::Utc;
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, cache::CacheBuiltinWorkflow,
};
use noko_clock::SystemClock;
use noko_memory::cache::{CachePolicy, CachePut, CacheStore};
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{
        dispatch::MonitoredOutput,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    AdapterError, AdapterFuture, Attachment, AttachmentProjector, ExecutionId, NodeOutcome,
    PluginExecutionRequest, PluginExecutor, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowDefinition, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

struct Ports;
impl BuiltinWorkflow for Ports {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected builtin".into())) })
    }
}
impl WorkflowCommand for Ports {
    fn arguments(
        &self,
        _: &AuthorizedPluginTarget,
        _: &PluginExecutionRequest,
    ) -> Result<Vec<String>, AdapterError> {
        unreachable!()
    }
    fn output(&self, _: &AuthorizedPluginTarget, _: &[u8]) -> Result<Value, AdapterError> {
        unreachable!()
    }
}
impl AttachmentProjector for Ports {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Ports {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}
impl StepExecutionDriver for Ports {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn publish(
        &self,
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        unreachable!()
    }
}

fn adapter(root: &Path, workflow: &str, grants: &[&str]) -> Arc<WorkflowPluginAdapter<'static>> {
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(CacheBuiltinWorkflow {
        store: noko_adapter::workflow_plugin::composition::OwnerCacheStore::new(
            &noko_adapter::workflow_plugin::composition::OwnerRoot::new(
                root,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
        ),
        workflow_id: WorkflowId::new(workflow).unwrap(),
        allowed_scopes: grants
            .iter()
            .map(|s| (*s).to_owned())
            .collect::<BTreeSet<_>>(),
        maintenance_cache_ids: ["retrieval-cache".to_owned(), "x-gateway-test".to_owned()].into(),
        clock: Box::leak(Box::new(SystemClock)),
        fallback: ports,
    }));
    let admission = Box::leak(Box::new(
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
    ));
    let registry = Box::leak(Box::new(PluginInvocationRegistry::new()));
    let host = Box::leak(Box::new(PluginLaunchHost {
        app_root: root.to_owned(),
        owner_home: root.to_owned(),
        worker_executable: root.join("unused"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: BTreeMap::new(),
    }));
    Arc::new(WorkflowPluginAdapter {
        stores: &[],
        admission,
        registry,
        host,
        bindings: &[],
        commands: ports,
        builtins: builtin,
        caller_ceiling: ScopeSet::default(),
        timeout: Duration::from_secs(1),
    })
}

async fn run(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    action: &str,
    input: Value,
    config: Value,
    version: &str,
) -> Result<Value, StepFailure> {
    let id = format!("noko/cache-{action}");
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id": workflow_id, "nodes": [{"id":"n", "kind":"plugin", "pluginId":id, "version":version, "config":config}],
            "steps": [{"id":"step", "nodeId":"n"}]
        }))
        .unwrap(),
    )
    .unwrap();
    let catalog = PluginCatalog {
        allowed: [PluginId::new(&id).unwrap()].into(),
    };
    let workflow = Arc::new(
        DefaultValidator
            .validate(
                definition,
                &ValidationContext {
                    catalog: &catalog,
                    actions: &[],
                },
            )
            .unwrap(),
    );
    let now = Utc::now();
    let session_id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: session_id.clone(),
        root_session_id: session_id,
        parent_session_id: None,
        workflow_id: WorkflowId::new(workflow_id).unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: None,
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let driver = DispatchDriver {
        workflow,
        nodes: BTreeMap::from([(
            NodeId::new("n").unwrap(),
            DispatchNode::Plugin {
                input,
                attachments: vec![],
            },
        )]),
        monitored: Arc::new(Ports),
        output: Arc::new(Ports),
        clock: Arc::new(SystemClock),
        plugin_resolver: None,
        plugin_executor: Some(adapter),
        projector: Arc::new(Ports),
        distributed: None,
    };
    driver
        .execute_and_validate(
            &driver.workflow.steps[0],
            &snapshot,
            &ExecutionId::new("attempt").unwrap(),
            CancellationToken::new(),
        )
        .await
        .map(|o| o.accepted_output)
}

#[tokio::test]
async fn cache_operations_use_authorized_workflow_and_persist() {
    let root = std::env::temp_dir().join(format!("noko-cache-dispatch-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = root.canonicalize().unwrap();
    let bound = adapter(&root, "flow", &["shared"]);
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/cache-get").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "flow".into(),
        input: json!({"key":"item"}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert!(bound.execute(&target, &request).await.is_err());
    let empty = json!({});
    let now = Utc::now().to_rfc3339();

    let result = run(
        bound.clone(),
        "flow",
        "configure",
        empty.clone(),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(result["stats"]["policy"]["ttlSeconds"], 86_400);
    let put = run(
        bound.clone(),
        "flow",
        "put",
        json!({"key":"item","fetchedAt":now,"payload":{"value":42}}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(put["results"][0]["status"], "stored");
    let revision = put["results"][0]["entry"]["revision"]
        .as_str()
        .unwrap()
        .to_owned();
    drop(bound);
    let reopened = adapter(&root, "flow", &["shared"]);
    let get = run(
        reopened.clone(),
        "flow",
        "get",
        json!({"key":"item"}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(get["results"][0]["entry"]["payload"], json!({"value":42}));
    let missing = run(
        reopened.clone(),
        "flow",
        "get",
        json!({"scope":"shared","key":"item"}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(missing["results"][0]["status"], "miss");
    let rendered = run(
        reopened.clone(),
        "flow",
        "get",
        json!({"lookup":"item"}),
        json!({"key":"{{input.lookup}}"}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(
        rendered["results"][0]["entry"]["payload"],
        json!({"value":42})
    );
    let protect = run(
        reopened.clone(),
        "flow",
        "protect",
        json!({"entries":[{"key":"item","revision":revision,"protectFromEviction":true}]}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(protect["results"][0]["status"], "protected");
    let reconcile = run(
        reopened.clone(),
        "flow",
        "reconcile",
        json!({"references":[]}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(reconcile["results"][0]["status"], "released");
    let prune = run(
        reopened.clone(),
        "flow",
        "prune",
        empty.clone(),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(prune["stats"]["entryCount"], 1);
    let deleted = run(
        reopened.clone(),
        "flow",
        "delete",
        json!({"key":"item","expectedRevision":revision}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(deleted["deletedCount"], 1);
    let maintained = run(
        reopened.clone(),
        "flow",
        "maintain",
        json!({"cacheIds":["retrieval-cache"]}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(maintained["status"], "ok");
    assert_eq!(maintained["cacheCount"], 1);

    assert!(
        run(
            reopened.clone(),
            "other",
            "get",
            json!({"key":"item"}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "get",
            json!({"scope":"forbidden","key":"item"}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "get",
            json!({"cacheId":"x-gateway-test","key":"item"}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "get",
            json!({"cacheId":"x-plugin-test","key":"item"}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "get",
            json!({"cacheRoot":"/tmp","key":"item"}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "maintain",
            json!({"cacheIds":["ungranted"]}),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened.clone(),
            "flow",
            "get",
            json!({"key":"item"}),
            json!({"key":"{{input.missing"}),
            "1"
        )
        .await
        .is_err()
    );
    assert!(
        run(
            reopened,
            "flow",
            "get",
            json!({"key":"item"}),
            json!({}),
            "2"
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn reserved_runtime_cache_maintenance_uses_stored_policy_without_row_access() {
    let root = std::env::temp_dir().join(format!(
        "noko-cache-reserved-dispatch-{}",
        std::process::id()
    ));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let store = CacheStore::new(
        noko_adapter::workflow_plugin::composition::OwnerRoot::new(
            &root,
            &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
        )
        .unwrap()
        .as_path(),
    );
    let old = Utc::now() - chrono::Duration::seconds(10);
    store
        .configure(
            "seed",
            CachePolicy {
                ttl_seconds: 1,
                max_bytes: 1_000_000,
            },
            old.timestamp_millis(),
        )
        .unwrap();
    store
        .put(
            "seed",
            "runtime",
            &[CachePut {
                key: "private-key".into(),
                fetched_at: old.to_rfc3339(),
                payload: json!({"providerContent":"private-value"}),
                protect_from_eviction: false,
            }],
            old.timestamp_millis(),
        )
        .unwrap();
    let owner_root = noko_adapter::workflow_plugin::composition::OwnerRoot::new(
        &root,
        &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
    )
    .unwrap();
    std::fs::rename(
        owner_root.as_path().join("seed.cache.sqlite"),
        owner_root.as_path().join("x-gateway-test.cache.sqlite"),
    )
    .unwrap();

    let bound = adapter(&root, "flow", &[]);
    let maintained = run(
        bound.clone(),
        "flow",
        "maintain",
        json!({"cacheIds":["x-gateway-test"]}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(maintained["status"], "ok");
    assert_eq!(maintained["cacheCount"], 1);
    assert_eq!(maintained["expiredEntryCount"], 1);
    assert_eq!(maintained["entryCount"], 0);
    let output = maintained.to_string();
    assert!(!output.contains("private-key"));
    assert!(!output.contains("private-value"));
    assert!(!output.contains("providerContent"));
    assert!(maintained.get("results").is_none());
    for action in [
        "configure",
        "put",
        "get",
        "delete",
        "prune",
        "protect",
        "reconcile",
    ] {
        assert!(
            run(
                bound.clone(),
                "flow",
                action,
                json!({"cacheId":"x-gateway-test", "key":"private-key"}),
                json!({}),
                "1",
            )
            .await
            .is_err(),
            "reserved cache operation {action} must be denied"
        );
    }
    assert!(
        run(
            bound,
            "flow",
            "maintain",
            json!({"cacheIds":["x-gateway-ungranted"]}),
            json!({}),
            "1",
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn authored_exchange_checks_revision_scope_budget_and_reopen() {
    let root = std::env::temp_dir().join(format!("noko-exchange-dispatch-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let root = root.as_path();
    let first = adapter(root, "flow", &["shared"]);
    let fetched = Utc::now().to_rfc3339();
    let request =
        json!({"key":"item", "fetchedAt":fetched, "payload":{"n":1}, "expectedRevision":null});
    let result = run(
        first.clone(),
        "flow",
        "exchange",
        request.clone(),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    let revision = result["revision"].as_str().unwrap();
    assert!(
        run(
            first.clone(),
            "flow",
            "exchange",
            request.clone(),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    let second = adapter(root, "other", &[]);
    assert!(
        run(
            second.clone(),
            "other",
            "exchange",
            request.clone(),
            json!({}),
            "1"
        )
        .await
        .is_ok()
    );
    let mut update = request.clone();
    update["expectedRevision"] = json!(revision);
    update["payload"] = json!({"n":2});
    update["maxOutputBytes"] = json!(1);
    assert!(
        run(
            first.clone(),
            "flow",
            "exchange",
            update.clone(),
            json!({}),
            "1"
        )
        .await
        .is_err()
    );
    update["maxOutputBytes"] = json!(1024);
    let updated = run(
        adapter(root, "flow", &[]),
        "flow",
        "exchange",
        update.clone(),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_ne!(updated["revision"], result["revision"]);
    assert!(
        run(first, "flow", "exchange", update, json!({}), "1")
            .await
            .is_err()
    );
    let read = run(
        adapter(root, "flow", &[]),
        "flow",
        "get",
        json!({"key":"item"}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(read["results"][0]["entry"]["payload"], json!({"n":2}));
    let current_revision = updated["revision"].as_str().unwrap();
    let left = json!({"key":"item", "fetchedAt":fetched, "payload":{"n":3}, "expectedRevision":current_revision});
    let right = json!({"key":"item", "fetchedAt":fetched, "payload":{"n":4}, "expectedRevision":current_revision});
    // Competing transactions must have at most one successful replacement.
    let (left_result, right_result) = tokio::join!(
        run(
            adapter(root, "flow", &[]),
            "flow",
            "exchange",
            left,
            json!({}),
            "1"
        ),
        run(
            adapter(root, "flow", &[]),
            "flow",
            "exchange",
            right,
            json!({}),
            "1"
        )
    );
    assert_ne!(left_result.is_ok(), right_result.is_ok());
    let read_other = run(
        second,
        "other",
        "get",
        json!({"key":"item"}),
        json!({}),
        "1",
    )
    .await
    .unwrap();
    assert_eq!(read_other["results"][0]["entry"]["payload"], json!({"n":1}));
}
