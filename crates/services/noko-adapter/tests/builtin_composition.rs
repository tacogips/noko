#![cfg(unix)]
use chrono::Utc;
use noko_adapter::workflow_plugin::{
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter,
    composition::BuiltinHost,
    data::{DataConfig, DataConfigProvider},
    persona_memory::PersonaMemoryGrant,
};
use noko_clock::SystemClock;
use noko_memory::store::records::RecordQueryLimits;
use noko_plugin::{
    invocation::{PluginInvocationRegistry, ScopeSet},
    launcher::PluginLaunchHost,
    lifecycle::PluginAdmission,
    manifest::Platform,
};
use noko_publicweb::{
    browser::{GuardedFetch, UnavailableBridge},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse},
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
    PluginExecutionRequest, ProjectedAttachment, ProjectionError, SessionId, SessionSnapshot,
    SessionStatus, StepExecution,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowDefinition, WorkflowId},
    plugin::AuthorizedPluginTarget,
    validate::{DefaultValidator, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, future::Future, pin::Pin, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
struct Ports;
struct ContextProbe;
impl BuiltinWorkflow for ContextProbe {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("step context required".into())) })
    }
    fn execute_for_step<'a>(
        &'a self,
        id: &'a str,
        _: &'a PluginExecutionRequest,
        _: noko_session::PluginAuthoredContext<'a>,
        context: noko_session::PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            Ok(NodeOutcome {
                output: json!({"id": id, "workflow": context.workflow_id.as_str(), "step": context.step_id.as_str(), "group": context.fanout_join.map(|join| join.group_id)}),
            })
        })
    }
}

#[tokio::test]
async fn git_and_gather_routes_forward_step_context_after_authorization() {
    use noko_session::{
        PluginAuthoredContext, PluginDispatchContext, PluginExecutor, PluginFanoutJoinContext,
    };
    use std::os::unix::fs::PermissionsExt;
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../target/test-tmp");
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join(format!("context-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&path).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = path.canonicalize().unwrap();
    let mut adapter = adapter(&path);
    Arc::get_mut(&mut adapter).unwrap().builtins = &ContextProbe;
    let workflow = WorkflowId::new("flow").unwrap();
    let step = StepId::new("step").unwrap();
    let session = SessionId::new("session").unwrap();
    let source = ExecutionId::new("source").unwrap();
    let context = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: None,
        fanout_join: Some(PluginFanoutJoinContext {
            parent_session_id: &session,
            source_execution_id: &source,
            group_id: "group",
        }),
    };
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    for id in [
        "noko/git-commit",
        "noko/git-push",
        "noko/git-publish-branch",
        "noko/array-gather",
    ] {
        let target = AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new(id).unwrap(),
        };
        let result = adapter
            .execute_for_step(&target, &request, PluginAuthoredContext::default(), context)
            .await
            .unwrap();
        assert_eq!(
            result.output,
            json!({"id": id, "workflow":"flow", "step":"step", "group":"group"})
        );
    }
    request.cancel.cancel();
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/git-commit").unwrap(),
    };
    assert!(
        adapter
            .execute_for_step(&target, &request, PluginAuthoredContext::default(), context)
            .await
            .is_err()
    );
    std::fs::remove_dir_all(path).unwrap();
}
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

struct Provider;
impl DataConfigProvider for Provider {
    fn configuration(
        &self,
        _: &str,
        _: &PluginExecutionRequest,
    ) -> Result<DataConfig, AdapterError> {
        Ok(DataConfig {
            version: None,
            config: json!({"payload":{"trusted":true}})
                .as_object()
                .unwrap()
                .clone(),
        })
    }
}
struct NoNetwork;
impl GuardedFetch for NoNetwork {
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a FetchOptions<'a>,
        _: &'a CancellationToken,
        _: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async { panic!("network must not be used") })
    }
}
fn adapter(root: &std::path::Path) -> Arc<WorkflowPluginAdapter<'static>> {
    persona_adapter(root, None, false)
}
fn persona_adapter(
    root: &std::path::Path,
    grant: Option<PersonaMemoryGrant>,
    allowed: bool,
) -> Arc<WorkflowPluginAdapter<'static>> {
    persona_adapter_with_scopes(
        root,
        grant,
        allowed,
        false,
        &[
            "noko/chat-persona-memory-read",
            "noko/chat-persona-memory-write",
        ],
    )
}
fn persona_adapter_with_scopes(
    root: &std::path::Path,
    grant: Option<PersonaMemoryGrant>,
    allowed: bool,
    routines_enabled: bool,
    scopes: &[&str],
) -> Arc<WorkflowPluginAdapter<'static>> {
    let root = root.to_owned();
    let ports = Box::leak(Box::new(Ports));
    let builtin = Box::leak(Box::new(BuiltinHost {
        workflow_id: WorkflowId::new("flow").unwrap(),
        data_config: &Provider,
        owner_root: noko_adapter::workflow_plugin::composition::OwnerRoot::new(&root, "test-owner")
            .unwrap(),
        kv_store_id: "state".into(),
        kv_scopes: Default::default(),
        cache_scopes: Default::default(),
        maintenance_cache_ids: Default::default(),
        allowed_memories: if allowed {
            ["persona-chat-memory".to_owned()].into()
        } else {
            Default::default()
        },
        persona_memory: grant,
        memory_query_limits: RecordQueryLimits::default(),
        default_node_id: None,
        routines_enabled,
        activator: None,
        bot_exists: None,
        intent_root: root.clone(),
        intent_store_id: "intent".into(),
        intent_scope: "workflow".into(),
        clock: &SystemClock,
        fetcher: &NoNetwork,
        browser: &UnavailableBridge,
        discovery_providers: &[],
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
    }));
    let admission = Box::leak(Box::new(
        PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap(),
    ));
    let registry = Box::leak(Box::new(PluginInvocationRegistry::new()));
    let host = Box::leak(Box::new(PluginLaunchHost {
        app_root: root.clone(),
        owner_home: root.clone(),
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
        caller_ceiling: ScopeSet::new(scopes.iter().copied()).unwrap(),
        timeout: Duration::from_secs(1),
    })
}
async fn run(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    action: &str,
    input: Value,
) -> Result<Value, StepFailure> {
    run_authored(adapter, workflow_id, action, input, None).await
}

async fn run_authored(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    action: &str,
    input: Value,
    config: Option<Value>,
) -> Result<Value, StepFailure> {
    let id = action.to_owned();
    let mut node = json!({"id":"n", "kind":"plugin", "pluginId":id});
    if let Some(config) = config {
        node["config"] = config;
        node["version"] = json!("1");
    }
    let definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({
            "id": workflow_id, "nodes": [node],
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
async fn validated_composition_dispatches_families_and_rejects_unavailable() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-composition-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let adapter = adapter(&root);
    assert_eq!(
        run(adapter.clone(), "flow", "noko/json-compose", json!({}))
            .await
            .unwrap(),
        json!({"trusted":true})
    );
    assert_eq!(
        run_authored(
            adapter.clone(),
            "flow",
            "noko/json-compose",
            json!({"value":42, "config":{"payload":"untrusted"}}),
            Some(json!({"payload":{"result":"{{input.value}}"}}))
        )
        .await
        .unwrap(),
        json!({"result":42})
    );
    let parsed = run_authored(adapter.clone(), "flow", "noko/public-web", json!({}), Some(json!({"action":"parse", "url":"https://example.test/", "bodyBase64":"PGh0bWw+PGJvZHk+SGVsbG88L2JvZHk+PC9odG1sPg=="}))).await.unwrap();
    assert!(parsed.to_string().contains("Hello"));
    assert!(
        run_authored(
            adapter.clone(),
            "flow",
            "noko/public-discovery",
            json!({}),
            Some(json!({"query":"synthetic", "providers":["github-repositories"]}))
        )
        .await
        .is_err()
    );
    assert!(
        run(
            adapter.clone(),
            "flow",
            "noko/kv-set",
            json!({"scope":"forbidden", "key":"k", "value":1})
        )
        .await
        .is_err()
    );
    let cancelled = CancellationToken::new();
    cancelled.cancel();
    let request = PluginExecutionRequest {
        operation_id: "op".into(),
        input: json!({}),
        attachments: vec![],
        cancel: cancelled,
    };
    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/kv-get").unwrap(),
    };
    use noko_session::{PluginAuthoredContext, PluginExecutor};
    let error = adapter
        .execute_for_workflow(
            &target,
            &request,
            PluginAuthoredContext::default(),
            &WorkflowId::new("flow").unwrap(),
        )
        .await
        .unwrap_err();
    assert!(error.to_string().contains("cancel"));
    assert_eq!(
        run(
            adapter.clone(),
            "flow",
            "noko/kv-set",
            json!({"key":"k", "value":42})
        )
        .await
        .unwrap()["saved"],
        true
    );
    assert_eq!(
        run(adapter.clone(), "flow", "noko/kv-get", json!({"key":"k"}))
            .await
            .unwrap()["value"],
        42
    );
    assert_eq!(
        run(adapter.clone(), "flow", "noko/cache-configure", json!({}))
            .await
            .unwrap()["stats"]["policy"]["ttlSeconds"],
        86400
    );
    assert!(
        run(adapter.clone(), "other", "noko/kv-get", json!({"key":"k"}))
            .await
            .is_err()
    );
    let error = run(
        adapter,
        "flow",
        "noko/workflow-create-register-run",
        json!({}),
    )
    .await
    .unwrap_err();
    assert!(format!("{error:?}").contains("unavailable"));
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn authored_page_state_dispatches_through_composed_host() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-page-host-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let host = adapter(&root);
    let updated = run_authored(host.clone(), "flow", "noko/page-state", json!({"value":{"done":true}}), Some(json!({"action":"update","pageId":"page","expectedRevision":0,"state":"{{input.value}}"}))).await.unwrap();
    assert_eq!(updated["payload"]["revision"], 1);
    let loaded = run_authored(
        host.clone(),
        "flow",
        "noko/page-state",
        json!({}),
        Some(json!({"action":"load","pageId":"page"})),
    )
    .await
    .unwrap();
    assert_eq!(loaded["payload"]["state"], json!({"done":true}));
    assert!(
        run_authored(
            host.clone(),
            "flow",
            "noko/page-state",
            json!({}),
            Some(json!({"action":"load","pageId":"page","scope":"other"}))
        )
        .await
        .is_err()
    );
    assert!(
        run_authored(
            host,
            "other",
            "noko/page-state",
            json!({}),
            Some(json!({"action":"load","pageId":"page"}))
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn persona_memory_authored_dispatch_requires_grant_and_isolates_scope_after_reopen() {
    use std::os::unix::fs::PermissionsExt;
    let root = std::env::temp_dir().join(format!("noko-persona-memory-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let grant = |scope: &str| PersonaMemoryGrant {
        memory_id: "persona-chat-memory".into(),
        bot_id: "invented-bot".into(),
        scope: scope.into(),
    };
    let write = "noko/chat-persona-memory-write";
    let read = "noko/chat-persona-memory-read";
    let input =
        json!({"replyText":"Synthetic reply", "memoryEntries":["Synthetic remembered preference"]});
    assert!(
        run_authored(
            persona_adapter(&root, None, true),
            "flow",
            write,
            input.clone(),
            Some(json!({}))
        )
        .await
        .is_err()
    );
    assert!(
        run_authored(
            persona_adapter(&root, Some(grant("room-a")), false),
            "flow",
            write,
            input.clone(),
            Some(json!({}))
        )
        .await
        .is_err()
    );
    let caller_without_write = persona_adapter_with_scopes(
        &root,
        Some(grant("room-a")),
        true,
        false,
        &["noko/chat-persona-memory-read"],
    );
    assert!(
        run_authored(
            caller_without_write,
            "flow",
            write,
            input.clone(),
            Some(json!({}))
        )
        .await
        .is_err()
    );
    let host = persona_adapter(&root, Some(grant("room-a")), true);
    assert!(
        run_authored(
            host.clone(),
            "flow",
            write,
            input.clone(),
            Some(json!({"teamPersonaIds": []}))
        )
        .await
        .is_err()
    );
    assert_eq!(
        run_authored(host.clone(), "flow", read, json!({}), Some(json!({})))
            .await
            .unwrap()["memoryRecordCount"],
        0
    );
    assert!(
        run_authored(
            host.clone(),
            "flow",
            write,
            input.clone(),
            Some(json!({"maxPayloadBytes": 100}))
        )
        .await
        .is_err()
    );
    assert_eq!(
        run_authored(host.clone(), "flow", read, json!({}), Some(json!({})))
            .await
            .unwrap()["memoryRecordCount"],
        0
    );
    let allowed = run_authored(
        host.clone(),
        "flow",
        write,
        json!({"replyText":"Summary. Ask Alice next!", "handoff_alice":true}),
        Some(json!({"teamPersonaIds":["alice","bob"]})),
    )
    .await
    .unwrap();
    assert_eq!(allowed["when"]["handoff_alice"], true);
    assert_eq!(allowed["payload"]["replyText"], "Summary. Ask Alice next!");
    let route = run_authored(
        host.clone(),
        "flow",
        write,
        json!({"replyText":"Alice was right. Ask Alice next!", "handoff_alice":true, "handoffTrail":["alice"]}),
        Some(json!({"teamPersonaIds":["alice","bob"]})),
    )
    .await
    .unwrap();
    assert_eq!(route["when"]["handoff_alice"], false);
    assert_eq!(route["payload"]["replyText"], "Alice was right.");
    assert_eq!(
        route["payload"]["handoffGuard"]["reason"],
        "target-persona-already-replied"
    );
    let saved = run_authored(host.clone(), "flow", write, input.clone(), Some(json!({})))
        .await
        .unwrap();
    assert_eq!(saved["payload"]["memory"]["entriesWritten"], 1);
    assert_eq!(saved["payload"]["memory"]["recordIds"], json!([1]));
    assert!(saved["payload"]["memory"]["recordedAt"].as_str().is_some());
    assert_eq!(saved["when"]["always"], true);
    let replay = run_authored(host.clone(), "flow", write, input, Some(json!({})))
        .await
        .unwrap();
    assert_eq!(replay["payload"]["memory"]["idempotentReplay"], true);
    assert!(
        run_authored(
            host,
            "flow",
            write,
            json!({"replyText":"different", "memoryEntries":["Different content"]}),
            Some(json!({}))
        )
        .await
        .is_err()
    );
    let reopened = persona_adapter(&root, Some(grant("room-a")), true);
    let loaded = run_authored(reopened, "flow", read, json!({}), Some(json!({})))
        .await
        .unwrap();
    assert_eq!(
        loaded["records"][0]["payload"]["content"],
        "Synthetic remembered preference"
    );
    assert_eq!(loaded["records"][0]["recordId"], 1);
    assert!(loaded["records"][0]["registeredAt"].as_str().is_some());
    assert!(
        loaded["memoryMarkdown"]
            .as_str()
            .unwrap()
            .contains("# record-1")
    );
    let isolated = persona_adapter(&root, Some(grant("room-b")), true);
    let empty = run_authored(isolated, "flow", read, json!({}), Some(json!({})))
        .await
        .unwrap();
    assert_eq!(empty["memoryRecordCount"], 0);
    let wrong = PersonaMemoryGrant {
        memory_id: "other-memory".into(),
        ..grant("room-a")
    };
    assert!(
        run_authored(
            persona_adapter(&root, Some(wrong), true),
            "flow",
            read,
            json!({}),
            Some(json!({}))
        )
        .await
        .is_err()
    );
    let _ = std::fs::remove_dir_all(root);
}

#[tokio::test]
async fn routine_storage_is_created_only_for_routine_calls() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let owner =
        noko_adapter::workflow_plugin::composition::OwnerRoot::new(&root, "test-owner").unwrap();
    let routines = owner.as_path().join("routines");
    let host = persona_adapter_with_scopes(&root, None, false, true, &[]);
    run(
        host.clone(),
        "flow",
        "noko/kv-set",
        json!({"key":"k", "value":42}),
    )
    .await
    .unwrap();
    assert!(!routines.exists());
    let created = run(
        host.clone(),
        "flow",
        "noko/routine-create",
        json!({"name":"n", "task":"t", "workflow":"flow", "every":"5m"}),
    )
    .await
    .unwrap();
    assert!(created["routine"].get("eventRoot").is_none());
    let listed = run(host, "flow", "noko/routine-list", json!({}))
        .await
        .unwrap();
    assert_eq!(listed["count"], 1);
    assert!(routines.exists());
}
