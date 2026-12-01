use super::*;
use crate::workflow_ops::{PinnedWorkflow, WorkflowOpsGrant};
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_plugin::invocation::ScopeSet;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_session::{
    AdapterFuture, ExecutionId, PluginExecutionIdentity, SessionId, SessionSnapshot, StepExecution,
};
use noko_workflow::model::StepId;
use serde_json::{Value, json};
use std::{collections::BTreeSet, fs, num::NonZeroU32, os::unix::fs::PermissionsExt, sync::Arc};
#[path = "context_runner_test.rs"]
mod runner_test;

struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(unauthorized()) })
    }
}
fn snapshot(id: &str, status: SessionStatus) -> SessionSnapshot {
    let session = SessionId::new(id).unwrap();
    let time = chrono::Utc::now();
    SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session,
        parent_session_id: None,
        workflow_id: WorkflowId::new("example").unwrap(),
        status,
        failure_kind: None,
        current_step_id: Some(StepId::new("step").unwrap()),
        created_at: time,
        updated_at: time,
        executions: if status == SessionStatus::Running {
            vec![StepExecution {
                execution_id: ExecutionId::new("attempt").unwrap(),
                step_id: StepId::new("step").unwrap(),
                node_id: noko_workflow::model::NodeId::new("context").unwrap(),
                attempt: 1,
                status: ExecutionStatus::Running,
                failure_kind: None,
                failure_reason: None,
                input_snapshot: Value::Null,
                accepted_output: None,
                output_digest: None,
                started_at: time,
                completed_at: None,
                tokens: 0,
                cost: 0,
                duration_ms: 0,
                backend: None,
                metadata: Value::Null,
            }]
        } else {
            vec![]
        },
        messages: vec![],
        variables: Value::Null,
        recovery_lineage: None,
        metadata: Value::Null,
    }
}

#[tokio::test]
async fn catalog_and_durable_authority_require_exact_current_invocation() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let registry_path = root.join("temporary-workflows");
    let state = registry_path.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(registry_path.join("example")).unwrap();
    fs::write(registry_path.join("example/workflow.json"), r#"{"id":"example","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"}],"steps":[{"id":"step","nodeId":"context"}]}"#).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(registry_path, root.clone()),
    ));
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "example".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.clone().unwrap();
    let pin = PinnedWorkflow {
        origin_id: source.origin_id.clone(),
        mutable_registry_digest: source.mutable_registry_digest.clone(),
        definition_revision: source.definition_revision.clone(),
    };
    let admission = json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let database = root.join("database");
    fs::create_dir(&database).unwrap();
    fs::set_permissions(&database, fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&database).unwrap(),
    ));
    store
        .create_owned_snapshot_with_admission(
            &snapshot("previous", SessionStatus::Failed),
            "owner",
            "example",
            &admission,
        )
        .unwrap();
    store
        .create_owned_snapshot_with_admission(
            &snapshot("current", SessionStatus::Running),
            "owner",
            "example",
            &admission,
        )
        .unwrap();
    let mut recursive = snapshot("recursive", SessionStatus::Running);
    recursive.root_session_id = SessionId::new("current").unwrap();
    recursive.parent_session_id = Some(SessionId::new("current").unwrap());
    store
        .create_owned_snapshot_with_admission(&recursive, "owner", "example", &admission)
        .unwrap();
    let workflow = WorkflowId::new("example").unwrap();
    let step = StepId::new("step").unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: SessionId::new("current").unwrap(),
        step_execution_id: ExecutionId::new("attempt").unwrap(),
        attempt: NonZeroU32::MIN,
        predecessors: vec![],
    };
    let request = PluginExecutionRequest {
        operation_id: noko_runner::dispatch::plugin::operation_id("current", "attempt"),
        input: Value::Null,
        attachments: vec![],
        cancel: tokio_util::sync::CancellationToken::new(),
    };
    let context = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: Some(&identity),
        fanout_join: None,
    };
    let mut host = WorkflowOpsExecutor {
        fallback: Arc::new(Fallback),
        grant: Some(WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: workflow.clone(),
            pinned: Some(pin.clone()),
            allowed: BTreeSet::from(["noko/improve-workflow-context".into()]),
            create: None,
            private: None,
            nested_depth_remaining: 0,
        }),
        ceiling: ScopeSet::new(["noko/improve-workflow-context"]).unwrap(),
        owner: Some("owner".into()),
        origin: Some(pin.origin_id.clone()),
        catalog: Some(catalog),
        store: Some(store),
        create_port: None,
        apply_port: None,
    };
    let call = |host: &WorkflowOpsExecutor, request: &PluginExecutionRequest| {
        execute(host, request, PluginAuthoredContext::default(), context)
    };
    let result = call(&host, &request).unwrap();
    assert_eq!(result.output["runDigest"]["sessionId"], "previous");
    let nested_identity = PluginExecutionIdentity {
        workflow_execution_id: SessionId::new("recursive").unwrap(),
        ..identity.clone()
    };
    let nested_context = PluginDispatchContext {
        execution_identity: Some(&nested_identity),
        ..context
    };
    let nested_request = PluginExecutionRequest {
        operation_id: noko_runner::dispatch::plugin::operation_id("recursive", "attempt"),
        ..request.clone()
    };
    assert!(
        execute(
            &host,
            &nested_request,
            PluginAuthoredContext::default(),
            nested_context
        )
        .is_err()
    );
    let forged = PluginExecutionRequest {
        operation_id: "forged".into(),
        ..request.clone()
    };
    assert!(call(&host, &forged).is_err());
    host.owner = Some("wrong".into());
    assert!(call(&host, &request).is_err());
    host.owner = Some("owner".into());
    host.origin = Some("wrong".into());
    assert!(call(&host, &request).is_err());
    host.origin = Some(pin.origin_id.clone());
    host.grant
        .as_mut()
        .unwrap()
        .pinned
        .as_mut()
        .unwrap()
        .definition_revision = "wrong".into();
    assert!(call(&host, &request).is_err());
    host.grant.as_mut().unwrap().pinned = None;
    assert!(call(&host, &request).is_err());
    host.grant.as_mut().unwrap().pinned = Some(pin);
    // The production create port is absent by default, including for an admitted call.
    let original_grant = host.grant.clone();
    let create_id = "noko/workflow-create-register-run";
    let grant = host.grant.as_mut().unwrap();
    grant.allowed.insert(create_id.into());
    grant.create = Some(crate::workflow_ops::CreatePolicy {
        backend_models: BTreeSet::from([("synthetic".into(), "test".into())]),
        id_prefix: "gen".into(),
        max_prompt_bytes: 100,
        host: None,
    });
    grant.nested_depth_remaining = 1;
    host.ceiling = ScopeSet::new(["noko/improve-workflow-context", create_id]).unwrap();
    let create_request = PluginExecutionRequest {
        input: json!({"prompt":"hello", "backend":"synthetic", "model":"test"}),
        ..request.clone()
    };
    let denied = host
        .execute_for_step(
            create_id,
            &create_request,
            PluginAuthoredContext::default(),
            context,
        )
        .await
        .unwrap_err();
    assert_eq!(denied.0, "workflow operation unauthorized");
    let wrong_backend = PluginExecutionRequest {
        input: json!({"prompt":"hello", "backend":"wrong", "model":"test"}),
        ..create_request.clone()
    };
    assert_eq!(
        host.execute_for_step(
            create_id,
            &wrong_backend,
            PluginAuthoredContext::default(),
            context
        )
        .await
        .unwrap_err()
        .0,
        "workflow operation unauthorized"
    );
    host.grant.as_mut().unwrap().nested_depth_remaining = 0;
    assert_eq!(
        host.execute_for_step(
            create_id,
            &create_request,
            PluginAuthoredContext::default(),
            context
        )
        .await
        .unwrap_err()
        .0,
        "workflow operation unauthorized"
    );
    host.grant = original_grant;
    host.ceiling = ScopeSet::new(["noko/improve-workflow-context"]).unwrap();
    runner_test::run(host, bundle, admission).await;
}
