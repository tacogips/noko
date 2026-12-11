use super::*;
use crate::workflow_ops::{PinnedWorkflow, WorkflowOpsGrant};
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_plugin::invocation::ScopeSet;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_session::{
    AdapterFuture, CommunicationId, ExecutionId, ExecutionStatus, MessageDeliveryKind,
    MessageLifecycleStatus, PluginExecutionIdentity, SessionId, SessionSnapshot, SessionStatus,
    StepExecution, WorkflowMessage,
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId, WorkflowId},
    validate::PluginCatalog,
};
use std::{fs, num::NonZeroU32, os::unix::fs::PermissionsExt, sync::Arc};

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

#[tokio::test]
async fn receipt_apply_and_replay_check_persisted_provenance() {
    fixture(false, 0).await;
}

#[tokio::test]
async fn sequential_runner_persists_the_provenance_used_by_apply() {
    fixture(true, 0).await;
}

#[tokio::test]
async fn cancellation_before_fence_discards_prepared_publication() {
    fixture(false, 1).await;
}

#[tokio::test]
async fn cancellation_after_fence_commits_and_exactly_replays() {
    fixture(false, 2).await;
}

async fn fixture(runner: bool, cancellation: u8) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let registry_path = root.join("temporary-workflows");
    let state = registry_path.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(root.join("project")).unwrap();
    fs::create_dir(root.join("history")).unwrap();
    fs::create_dir(registry_path.join("example")).unwrap();
    let raw = r#"{"id":"example","nodes":[{"id":"context","kind":"plugin","pluginId":"noko/improve-workflow-context"},{"id":"proposer","kind":"agent"},{"id":"apply","kind":"plugin","pluginId":"noko/improve-workflow-apply"}],"steps":[{"id":"context","nodeId":"context","transitions":[{"toStepId":"proposer"}]},{"id":"proposer","nodeId":"proposer","transitions":[{"toStepId":"apply"}]},{"id":"apply","nodeId":"apply"}]}"#;
    fs::write(registry_path.join("example/workflow.json"), raw).unwrap();
    let registry = || {
        MutableRegistry::with_history_home(
            registry_path.clone(),
            root.clone(),
            root.join("history"),
        )
    };
    let catalog = Arc::new(Catalog::new(root.join("project"), root.clone(), registry()));
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "example".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.unwrap();
    let document = catalog.open_pinned_definition(&source).unwrap();
    let service = Arc::new(RegistryService::with_shared_catalog(
        registry(),
        catalog.clone(),
    ));
    let pin = PinnedWorkflow {
        origin_id: source.origin_id.clone(),
        mutable_registry_digest: source.mutable_registry_digest.clone(),
        definition_revision: source.definition_revision.clone(),
    };
    let admission = json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let db = root.join("database");
    fs::create_dir(&db).unwrap();
    fs::set_permissions(&db, fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&db).unwrap(),
    ));
    let ctx = json!({"status":"ok","baseRevision":pin.definition_revision,"originId":pin.origin_id,"definition":document.authored_view().unwrap(),"evidence":[{"id":"failure"}]});
    let proposal = json!({"reason":"improve","evidenceIds":["failure"],"patch":[{"op":"add","path":"/workflow.json/description","value":"improved"}]});
    let time = chrono::Utc::now();
    let execution = |id: &str, status, output: Option<Value>| StepExecution {
        execution_id: ExecutionId::new(id).unwrap(),
        step_id: StepId::new(id).unwrap(),
        node_id: NodeId::new(id).unwrap(),
        attempt: 1,
        status,
        failure_kind: None,
        failure_reason: None,
        input_snapshot: Value::Null,
        output_digest: output
            .as_ref()
            .map(noko_runner::runner::rerun::history::commitment),
        accepted_output: output,
        started_at: time,
        completed_at: None,
        tokens: 0,
        cost: 0,
        duration_ms: 0,
        backend: None,
        metadata: Value::Null,
    };
    let message = |id: &str, payload| WorkflowMessage {
        communication_id: CommunicationId::new(id).unwrap(),
        from_step_id: StepId::new(id).unwrap(),
        to_step_id: StepId::new(if id == "context" { "proposer" } else { "apply" }).unwrap(),
        source_step_execution_id: ExecutionId::new(id).unwrap(),
        lifecycle_status: MessageLifecycleStatus::Delivered,
        delivery_kind: MessageDeliveryKind::Direct,
        payload,
        created_order: 0,
        created_at: time,
        transition_condition: None,
    };
    let session = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session.clone(),
        parent_session_id: None,
        workflow_id: WorkflowId::new("example").unwrap(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("apply").unwrap()),
        created_at: time,
        updated_at: time,
        executions: vec![
            execution("context", ExecutionStatus::Completed, Some(ctx.clone())),
            execution(
                "proposer",
                ExecutionStatus::Completed,
                Some(proposal.clone()),
            ),
            execution("apply", ExecutionStatus::Running, None),
        ],
        messages: vec![
            message("context", ctx.clone()),
            message("proposer", proposal.clone()),
        ],
        variables: Value::Null,
        recovery_lineage: None,
        metadata: Value::Null,
    };
    store
        .create_owned_snapshot_with_admission(&snapshot, "owner", "example", &admission)
        .unwrap();
    let mut wrong_source = snapshot.clone();
    wrong_source.session_id = SessionId::new("wrong-source").unwrap();
    wrong_source.root_session_id = wrong_source.session_id.clone();
    wrong_source.messages[1].from_step_id = StepId::new("context").unwrap();
    store
        .create_owned_snapshot_with_admission(&wrong_source, "owner", "example", &admission)
        .unwrap();
    let workflow = WorkflowId::new("example").unwrap();
    let step = StepId::new("apply").unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: session,
        step_execution_id: ExecutionId::new("apply").unwrap(),
        attempt: NonZeroU32::MIN,
        predecessors: vec![],
    };
    let request = PluginExecutionRequest {
        operation_id: noko_runner::dispatch::plugin::operation_id("session", "apply"),
        input: Value::Null,
        attachments: vec![],
        cancel: tokio_util::sync::CancellationToken::new(),
    };
    let dispatch = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: Some(&identity),
        fanout_join: None,
    };
    let host = WorkflowOpsExecutor {
        fallback: Arc::new(Fallback),
        grant: Some(WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: workflow.clone(),
            pinned: Some(pin.clone()),
            allowed: BTreeSet::from(["noko/improve-workflow-apply".into()]),
            create: None,
            private: None,
            nested_depth_remaining: 0,
        }),
        ceiling: ScopeSet::new(["noko/improve-workflow-apply"]).unwrap(),
        owner: Some("owner".into()),
        origin: Some(pin.origin_id),
        catalog: Some(catalog),
        store: Some(store),
        create_port: None,
        apply_port: None,
    };
    let plugins = PluginCatalog {
        allowed: BTreeSet::from([
            PluginId::new("noko/improve-workflow-context").unwrap(),
            PluginId::new("noko/improve-workflow-apply").unwrap(),
        ]),
    };
    let resources = Arc::new(crate::workflow_ops::ApplyHostResources {
        owner: "owner".into(),
        origin: source.origin_id.clone(),
        workflow: workflow.clone(),
        registry: registry(),
        service: service.clone(),
        plugins: plugins.clone(),
        actions: vec![],
        active: Arc::new(|_| true),
        excluded: BTreeSet::new(),
    });
    let (_composed_root, composed) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            host.grant.as_ref().unwrap().clone(),
            plugins.clone(),
            "owner",
            Some(resources.clone()),
        );
    let (_missing_root, missing_driver) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            host.grant.as_ref().unwrap().clone(),
            plugins.clone(),
            "owner",
            None,
        );
    let unverified = Arc::new(crate::workflow_ops::ApplyHostResources {
        owner: "owner".into(),
        origin: source.origin_id.clone(),
        workflow: workflow.clone(),
        registry: registry(),
        service: service.clone(),
        plugins: PluginCatalog::default(),
        actions: vec![],
        active: Arc::new(|_| true),
        excluded: BTreeSet::new(),
    });
    let (_unverified_root, unverified_driver) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            host.grant.as_ref().unwrap().clone(),
            plugins.clone(),
            "owner",
            Some(unverified),
        );
    let (_wrong_owner_root, wrong_owner_driver) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            host.grant.as_ref().unwrap().clone(),
            plugins.clone(),
            "other",
            Some(resources.clone()),
        );
    let mut wrong_origin_grant = host.grant.as_ref().unwrap().clone();
    wrong_origin_grant.pinned.as_mut().unwrap().origin_id = "wrong".into();
    let mut stale_grant = host.grant.as_ref().unwrap().clone();
    stale_grant.pinned.as_mut().unwrap().definition_revision = "stale".into();
    let (_stale_root, stale_driver) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            stale_grant,
            plugins.clone(),
            "owner",
            Some(resources.clone()),
        );
    let (_wrong_origin_root, wrong_origin_driver) =
        crate::builtin_execution::inline_catalog::receipt_tests::apply_driver(
            host.catalog.as_ref().unwrap().clone(),
            host.store.as_ref().unwrap().clone(),
            host.origin.as_ref().unwrap().clone(),
            wrong_origin_grant,
            plugins.clone(),
            "owner",
            Some(resources.clone()),
        );
    let excluded = BTreeSet::new();
    let fence_hook = |after: bool| {
        if (cancellation == 1 && !after) || (cancellation == 2 && after) {
            request.cancel.cancel();
        }
    };
    let port = ApplyPort {
        service: &service,
        validation: ValidationContext {
            catalog: &plugins,
            actions: &[],
        },
        active: &|_| true,
        excluded: &excluded,
        fence_hook: &fence_hook,
    };
    if cancellation != 0 {
        let result = execute(&host, &port, &request, dispatch);
        let record = host
            .store
            .as_ref()
            .unwrap()
            .definition_apply(&identity.workflow_execution_id, "owner")
            .unwrap()
            .unwrap();
        if cancellation == 1 {
            assert!(result.is_err());
            assert!(record.fence.is_none());
            assert!(record.settlement.is_none());
            assert_eq!(
                fs::read_to_string(registry_path.join("example/workflow.json")).unwrap(),
                raw
            );
        } else {
            let first = result.unwrap();
            assert!(record.fence.is_some());
            assert!(matches!(
                record.settlement,
                Some(DefinitionApplySettlement::Committed { .. })
            ));
            let retry = PluginExecutionRequest {
                cancel: tokio_util::sync::CancellationToken::new(),
                ..request.clone()
            };
            assert_eq!(
                execute(&host, &port, &retry, dispatch).unwrap().output,
                first.output
            );
            let changed = PluginExecutionRequest {
                input: json!({"changed": true}),
                ..retry
            };
            assert!(execute(&host, &port, &changed, dispatch).is_err());
        }
        return;
    }
    if runner {
        runner_test::run(
            &host, &composed, &document, &source, admission, ctx, proposal,
        )
        .await;
        return;
    }
    let forged = PluginExecutionRequest {
        operation_id: "forged".into(),
        ..request.clone()
    };
    assert!(execute(&host, &port, &forged, dispatch).is_err());
    let cancelled = PluginExecutionRequest {
        cancel: tokio_util::sync::CancellationToken::new(),
        ..request.clone()
    };
    cancelled.cancel.cancel();
    assert!(execute(&host, &port, &cancelled, dispatch).is_err());
    let wrong_identity = PluginExecutionIdentity {
        workflow_execution_id: SessionId::new("wrong-source").unwrap(),
        ..identity.clone()
    };
    let wrong_dispatch = PluginDispatchContext {
        execution_identity: Some(&wrong_identity),
        ..dispatch
    };
    let wrong_request = PluginExecutionRequest {
        operation_id: noko_runner::dispatch::plugin::operation_id("wrong-source", "apply"),
        ..request.clone()
    };
    assert!(execute(&host, &port, &wrong_request, wrong_dispatch).is_err());
    assert_eq!(
        fs::read_to_string(registry_path.join("example/workflow.json")).unwrap(),
        raw
    );
    assert!(
        host.execute_for_step(
            "noko/improve-workflow-apply",
            &request,
            Default::default(),
            dispatch
        )
        .await
        .is_err()
    );
    let target = noko_workflow::plugin::AuthorizedPluginTarget::BuiltIn {
        canonical_id: PluginId::new("noko/improve-workflow-apply").unwrap(),
    };
    let route = composed.plugin_executor.as_ref().unwrap();
    assert!(
        route
            .execute_for_step(&target, &cancelled, Default::default(), dispatch)
            .await
            .is_err()
    );
    for denied in [
        &missing_driver,
        &unverified_driver,
        &wrong_owner_driver,
        &wrong_origin_driver,
        &stale_driver,
    ] {
        assert!(
            denied
                .plugin_executor
                .as_ref()
                .unwrap()
                .execute_for_step(&target, &request, Default::default(), dispatch)
                .await
                .is_err()
        );
    }
    assert_eq!(
        fs::read_to_string(registry_path.join("example/workflow.json")).unwrap(),
        raw
    );

    let first = route
        .execute_for_step(&target, &request, Default::default(), dispatch)
        .await
        .unwrap();
    assert_eq!(first.output["status"], "applied");
    assert_eq!(
        execute(&host, &port, &request, dispatch).unwrap().output,
        first.output
    );
    assert_eq!(
        host.execute_for_step(
            "noko/improve-workflow-apply",
            &request,
            Default::default(),
            dispatch
        )
        .await
        .unwrap()
        .output,
        first.output
    );
    assert!(
        host.execute_for_step(
            "noko/improve-workflow-apply",
            &cancelled,
            Default::default(),
            dispatch
        )
        .await
        .is_err()
    );
    let mut wrong_owner = WorkflowOpsExecutor {
        owner: Some("other".into()),
        ..host
    };
    assert!(
        wrong_owner
            .execute_for_step(
                "noko/improve-workflow-apply",
                &request,
                Default::default(),
                dispatch
            )
            .await
            .is_err()
    );
    wrong_owner.owner = Some("owner".into());
    wrong_owner.origin = Some("wrong".into());
    assert!(
        wrong_owner
            .execute_for_step(
                "noko/improve-workflow-apply",
                &request,
                Default::default(),
                dispatch
            )
            .await
            .is_err()
    );
    let host = wrong_owner;
    assert_eq!(
        route
            .execute_for_step(&target, &request, Default::default(), dispatch)
            .await
            .unwrap()
            .output,
        first.output
    );
    assert!(
        route
            .execute_for_step(&target, &cancelled, Default::default(), dispatch)
            .await
            .is_err()
    );
    assert!(
        wrong_owner_driver
            .plugin_executor
            .as_ref()
            .unwrap()
            .execute_for_step(&target, &request, Default::default(), dispatch)
            .await
            .is_err()
    );
    assert!(
        wrong_origin_driver
            .plugin_executor
            .as_ref()
            .unwrap()
            .execute_for_step(&target, &request, Default::default(), dispatch)
            .await
            .is_err()
    );
    let altered = PluginExecutionRequest {
        input: json!({"forged":true}),
        ..request.clone()
    };
    assert!(execute(&host, &port, &altered, dispatch).is_err());
}

#[path = "apply_runner_test.rs"]
mod runner_test;
