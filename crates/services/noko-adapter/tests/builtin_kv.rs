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
    BuiltinWorkflow, WorkflowCommand, WorkflowPluginAdapter, kv::KvBuiltinWorkflow,
};
use noko_clock::SystemClock;
use noko_memory::kvstore::KvStore;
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
    PluginAuthoredContext, PluginExecutionRequest, PluginExecutor, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStatus, StepExecution,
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
    let builtin = Box::leak(Box::new(KvBuiltinWorkflow {
        store: noko_adapter::workflow_plugin::composition::OwnerKvStore::new(
            &noko_adapter::workflow_plugin::composition::OwnerRoot::new(
                root,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
            )
            .unwrap(),
            "state",
        )
        .unwrap(),
        workflow_id: WorkflowId::new(workflow).unwrap(),
        allowed_scopes: grants
            .iter()
            .map(|s| (*s).to_owned())
            .collect::<BTreeSet<_>>(),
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
) -> Result<Value, StepFailure> {
    run_authored(
        adapter,
        workflow_id,
        &format!("noko/kv-{action}"),
        input,
        None,
    )
    .await
}

async fn run_authored(
    adapter: Arc<WorkflowPluginAdapter<'static>>,
    workflow_id: &str,
    id: &str,
    input: Value,
    config: Option<Value>,
) -> Result<Value, StepFailure> {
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
        allowed: [PluginId::new(id).unwrap()].into(),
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
async fn runner_dispatches_bound_kv_and_enforces_isolation() {
    let root = std::env::temp_dir().join(format!("noko-kv-dispatch-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let owner_a = root.join("a");
    let owner_b = root.join("b");
    std::fs::create_dir(&owner_a).unwrap();
    std::fs::create_dir(&owner_b).unwrap();
    let bound = adapter(&owner_a, "flow", &["shared"]);
    let other_owner = adapter(&owner_b, "flow", &[]);

    let target = AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/kv-set").unwrap(),
    };
    let request = PluginExecutionRequest {
        operation_id: "flow".into(),
        input: json!({"key":"k","value":1}),
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    assert!(bound.execute(&target, &request).await.is_err());
    assert!(
        run(bound.clone(), "other", "set", json!({"key":"k","value":1}))
            .await
            .is_err()
    );
    assert!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"scope":"forbidden","key":"k","value":1})
        )
        .await
        .is_err()
    );
    assert!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"owner":"other","key":"k","value":1})
        )
        .await
        .is_err()
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"key":"k","value":{"n":1}})
        )
        .await
        .unwrap()["saved"],
        true
    );
    assert_eq!(
        run(bound.clone(), "flow", "get", json!({"key":"k"}))
            .await
            .unwrap()["value"],
        json!({"n":1})
    );
    assert_eq!(
        run(other_owner, "flow", "get", json!({"key":"k"}))
            .await
            .unwrap()["found"],
        false
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "set",
            json!({"scope":"shared","key":"p1","value":2})
        )
        .await
        .unwrap()["saved"],
        true
    );
    assert_eq!(
        run(
            bound.clone(),
            "flow",
            "list",
            json!({"scope":"shared","keyPrefix":"p"})
        )
        .await
        .unwrap()["keys"],
        json!(["p1"])
    );
    assert_eq!(
        run(bound.clone(), "flow", "delete", json!({"key":"k"}))
            .await
            .unwrap()["deleted"],
        true
    );
    assert_eq!(
        run(bound, "flow", "get", json!({"key":"k"})).await.unwrap()["found"],
        false
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn adapter_cancels_set_while_sqlite_write_lock_is_held() {
    let root = std::env::temp_dir().join(format!("noko-kv-cancel-{}", std::process::id()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let owner_root = noko_adapter::workflow_plugin::composition::OwnerRoot::new(
        &root,
        &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("test-owner"),
    )
    .unwrap();
    let store = KvStore::new(owner_root.as_path(), "state").unwrap();
    store.set("flow", "key", &json!(1), "first").unwrap();
    // Hold the write lock through the same Turso multi-process WAL engine the
    // store uses, so the adapter's writer genuinely waits on it.
    let lock = noko_sqlitex::turso::Database::open(
        &owner_root.as_path().join("state.sqlite"),
        noko_sqlitex::turso::OpenMode::ReadWriteExisting,
        &noko_sqlitex::turso::SqliteOptions::default(),
        CancellationToken::new(),
    )
    .unwrap();
    lock.connection().execute_batch("BEGIN IMMEDIATE").unwrap();

    let adapter = adapter(&root, "flow", &[]);
    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    let mut task = tokio::spawn(async move {
        let target = AuthorizedPluginTarget::BuiltIn {
            canonical_id: PluginId::new("noko/kv-set").unwrap(),
        };
        let request = PluginExecutionRequest {
            operation_id: "attempt".into(),
            input: json!({"key":"key","value":2}),
            attachments: vec![],
            cancel: worker_cancel,
        };
        adapter
            .execute_for_workflow(
                &target,
                &request,
                PluginAuthoredContext::default(),
                &WorkflowId::new("flow").unwrap(),
            )
            .await
    });
    assert!(
        tokio::time::timeout(Duration::from_millis(100), &mut task)
            .await
            .is_err()
    );
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(2), task)
        .await
        .unwrap()
        .unwrap();
    assert!(result.is_err());
    lock.connection().execute_batch("ROLLBACK").unwrap();
    let record = store.get_entry("flow", "key").unwrap().unwrap();
    assert_eq!(record.value, json!(1));
    assert_eq!(record.updated_at, "first");
    drop(lock);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn authored_checkpoint_dispatch_replays_after_reopen() {
    let root =
        std::env::temp_dir().join(format!("noko-checkpoint-dispatch-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let item = json!({"id":"a", "version":"1"});
    let send = |adapter, config| {
        run_authored(
            adapter,
            "flow",
            "noko/collection-checkpoint",
            json!({"cursor":{}}),
            Some(config),
        )
    };
    let first = adapter(&root, "flow", &[]);
    let out = send(first.clone(), json!({"action":"record","key":"k","expectedRevision":0,"items":[item],"cursor":"{{ input.cursor }}"})).await.unwrap();
    assert_eq!(out["payload"]["pendingCount"], 1);
    assert_eq!(out["when"]["acquire"], true);
    assert!(
        send(
            first.clone(),
            json!({"action":"record","key":"k","expectedRevision":0,"items":[],"cursor":null})
        )
        .await
        .is_err()
    );
    send(
        first,
        json!({"action":"acknowledge","key":"k","expectedRevision":1,"items":[item]}),
    )
    .await
    .unwrap();
    let reopened = adapter(&root, "flow", &[]);
    let out = send(
        reopened.clone(),
        json!({"action":"record","key":"k","expectedRevision":2,"items":[item],"cursor":null}),
    )
    .await
    .unwrap();
    assert_eq!(out["payload"]["pendingCount"], 0);
    assert_eq!(out["when"]["acquire"], false);
    assert!(
        send(
            reopened,
            json!({"action":"load","key":"k","scope":"forbidden"})
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn authored_page_state_revision_scope_bounds_and_reopen() {
    let root = std::env::temp_dir().join(format!("noko-page-state-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let send = |adapter, config| {
        run_authored(
            adapter,
            "flow",
            "noko/page-state",
            json!({"value":{"count":1}}),
            Some(config),
        )
    };
    let first = adapter(&root, "flow", &[]);
    let initial = send(first.clone(), json!({"action":"load","pageId":"a"}))
        .await
        .unwrap();
    assert_eq!(
        initial["payload"],
        json!({"pageId":"a","revision":0,"state":{}})
    );
    let updated = send(
        first.clone(),
        json!({"action":"update","pageId":"a","expectedRevision":0,"state":"{{ input.value }}"}),
    )
    .await
    .unwrap();
    assert_eq!(updated["payload"]["revision"], 1);
    assert!(
        send(
            first.clone(),
            json!({"action":"update","pageId":"a","expectedRevision":0,"state":{}})
        )
        .await
        .is_err()
    );
    assert!(
        send(
            first.clone(),
            json!({"action":"load","pageId":"a","scope":"other"})
        )
        .await
        .is_err()
    );
    assert!(send(first.clone(), json!({"action":"update","pageId":"a","expectedRevision":1,"state":{"large":"x".repeat(65_536)}})).await.is_err());
    assert!(
        send(
            first.clone(),
            json!({"action":"update","pageId":"a","expectedRevision":1,"state":[]})
        )
        .await
        .is_err()
    );
    let reopened = adapter(&root, "flow", &[]);
    let loaded = send(reopened.clone(), json!({"action":"load","pageId":"a"}))
        .await
        .unwrap();
    assert_eq!(loaded["payload"]["state"], json!({"count":1}));
    let retry = send(
        reopened.clone(),
        json!({"action":"update","pageId":"a","expectedRevision":1,"state":{"count":2}}),
    )
    .await
    .unwrap();
    assert_eq!(retry["payload"]["revision"], 2);
    let other = send(reopened.clone(), json!({"action":"load","pageId":"b"}))
        .await
        .unwrap();
    assert_eq!(other["payload"]["revision"], 0);
    assert!(
        run_authored(
            reopened.clone(),
            "flow",
            "noko/kv-delete",
            json!({"key":"noko/page-state/61"}),
            None
        )
        .await
        .is_err()
    );
    assert!(
        run_authored(
            reopened,
            "flow",
            "noko/collection-checkpoint",
            json!({}),
            Some(json!({"action":"load","key":"noko/page-state/61"}))
        )
        .await
        .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn authored_page_state_concurrent_updates_have_one_winner() {
    let root = std::env::temp_dir().join(format!("noko-page-state-race-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let first = adapter(&root, "flow", &[]);
    let second = adapter(&root, "flow", &[]);
    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    let task = |adapter, value, barrier: Arc<tokio::sync::Barrier>| {
        tokio::spawn(async move {
            barrier.wait().await;
            run_authored(adapter, "flow", "noko/page-state", json!({}), Some(json!({
            "action":"update", "pageId":"race", "expectedRevision":0, "state":{"value":value}
        }))).await
        })
    };
    let a = task(first, 1, barrier.clone());
    let b = task(second, 2, barrier);
    let (a, b) = tokio::join!(a, b);
    let (a, b) = (a.unwrap(), b.unwrap());
    assert_ne!(a.is_ok(), b.is_ok());
    let loaded = run_authored(
        adapter(&root, "flow", &[]),
        "flow",
        "noko/page-state",
        json!({}),
        Some(json!({"action":"load","pageId":"race"})),
    )
    .await
    .unwrap();
    assert_eq!(loaded["payload"]["revision"], 1);
    assert!(loaded["payload"]["state"]["value"] == 1 || loaded["payload"]["state"]["value"] == 2);
    std::fs::remove_dir_all(root).unwrap();
}
