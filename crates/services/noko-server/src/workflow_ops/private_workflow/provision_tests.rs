use super::*;
use crate::workflow_ops::{PinnedWorkflow, PrivatePolicy, WorkflowOpsGrant};
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_plugin::invocation::ScopeSet;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_sandbox::AdmissionPool;
use noko_session::{
    AdapterFuture, ExecutionId, ExecutionStatus, PluginExecutionIdentity, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_workflow::model::{NodeId, StepId};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs,
    num::NonZeroU32,
    os::unix::fs::PermissionsExt,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering},
    time::Duration,
};
use tokio_util::sync::CancellationToken;

struct Backend;
impl PrivateBackend for Backend {}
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
async fn pinned_catalog_and_running_attempt_reach_synthetic_container() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let registry_path = root.join("temporary-workflows");
    let state = registry_path.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(registry_path.join("example")).unwrap();
    fs::write(registry_path.join("example/workflow.json"), r#"{"id":"example","nodes":[{"id":"node","kind":"plugin","pluginId":"noko/private-workflow","version":"1","sandbox":{"backend":"container","ephemeralHome":true},"config":{"workflowId":"child","outputSchema":{"type":"object"}}}],"steps":[{"id":"step","nodeId":"node"}]}"#).unwrap();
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
    let document = catalog.open_pinned_definition(&source).unwrap();
    let admission = json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let database = root.join("database");
    fs::create_dir(&database).unwrap();
    fs::set_permissions(&database, fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(noko_store_sqlite::SqliteStore::from_database(
        noko_store_sqlite::schema::open(&database).unwrap(),
    ));
    let workflow = WorkflowId::new("example").unwrap();
    let step = StepId::new("step").unwrap();
    let session = SessionId::new("session").unwrap();
    let execution = ExecutionId::new("attempt").unwrap();
    let now = chrono::Utc::now();
    let snapshot = SessionSnapshot {
        session_id: session.clone(),
        root_session_id: session.clone(),
        parent_session_id: None,
        workflow_id: workflow.clone(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(step.clone()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: step.clone(),
            node_id: NodeId::new("node").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: Value::Null,
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: Value::Null,
        }],
        messages: vec![],
        variables: Value::Null,
        recovery_lineage: None,
        metadata: json!({"_nokoRecoveryWitness":{"instance":null,"definition":document.runtime.workflow,"payloads":document.runtime.node_payloads}}),
    };
    store
        .create_owned_snapshot_with_admission(&snapshot, "owner", "example", &admission)
        .unwrap();
    let backend: Arc<dyn PrivateBackend> = Arc::new(Backend);
    let sandbox: Sandbox =
        serde_json::from_value(json!({"backend":"container","ephemeralHome":true})).unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let pool =
        Arc::new(AdmissionPool::new(&root, 1, Duration::from_secs(1), Duration::ZERO).unwrap());
    let block = Arc::new(AtomicBool::new(false));
    let started = Arc::new(tokio::sync::Notify::new());
    let stopped = Arc::new(tokio::sync::Notify::new());
    let launcher = super::super::launcher::synthetic_launcher(
        backend.clone(),
        sandbox.clone(),
        pool,
        calls.clone(),
        block.clone(),
        started.clone(),
        stopped.clone(),
    );
    let resources = Arc::new(PrivateHostResources {
        owner: "owner".into(),
        origin: pin.origin_id.clone(),
        workflow: workflow.clone(),
        backend: backend.clone(),
        sandbox,
        launcher,
        runtime_environment: BTreeMap::new(),
    });
    let mut host = WorkflowOpsExecutor {
        fallback: Arc::new(Fallback),
        grant: Some(WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: workflow.clone(),
            pinned: Some(pin.clone()),
            allowed: BTreeSet::from(["noko/private-workflow".into()]),
            create: None,
            private: Some(PrivatePolicy {
                backend,
                host: Some(resources),
            }),
            nested_depth_remaining: 0,
        }),
        ceiling: ScopeSet::new(["noko/private-workflow"]).unwrap(),
        owner: Some("owner".into()),
        origin: Some(pin.origin_id),
        catalog: Some(catalog),
        store: Some(store),
        create_port: None,
        apply_port: None,
    };
    let identity = PluginExecutionIdentity {
        workflow_execution_id: session,
        step_execution_id: execution,
        attempt: NonZeroU32::MIN,
        predecessors: vec![],
    };
    let context = PluginDispatchContext {
        workflow_id: &workflow,
        step_id: &step,
        execution_identity: Some(&identity),
        fanout_join: None,
    };
    let request = PluginExecutionRequest {
        operation_id: noko_runner::dispatch::plugin::operation_id("session", "attempt"),
        input: Value::Null,
        attachments: vec![],
        cancel: CancellationToken::new(),
    };
    let config = json!({"workflowId":"child","outputSchema":{"type":"object"}});
    let authored = PluginAuthoredContext {
        version: Some("1"),
        config: config.as_object(),
    };
    let out = host
        .execute_for_step("noko/private-workflow", &request, authored, context)
        .await
        .unwrap();
    assert_eq!(out.output["rootOutput"], json!({"ok":true}));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let wrong_identity = PluginExecutionIdentity {
        attempt: NonZeroU32::new(2).unwrap(),
        ..identity.clone()
    };
    let wrong_context = PluginDispatchContext {
        execution_identity: Some(&wrong_identity),
        ..context
    };
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, wrong_context)
            .await
            .is_err()
    );
    let grant = host.grant.as_mut().unwrap();
    grant.workflow_id = WorkflowId::new("other").unwrap();
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, context)
            .await
            .is_err()
    );
    host.grant.as_mut().unwrap().workflow_id = workflow.clone();
    host.origin = Some("wrong".into());
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, context)
            .await
            .is_err()
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);

    host.origin = host
        .grant
        .as_ref()
        .unwrap()
        .pinned
        .as_ref()
        .map(|pin| pin.origin_id.clone());
    host.owner = Some("wrong".into());
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, context)
            .await
            .is_err()
    );
    host.owner = Some("owner".into());
    let wrong_config = json!({"workflowId":"other","outputSchema":{"type":"object"}});
    assert!(
        host.execute_for_step(
            "noko/private-workflow",
            &request,
            PluginAuthoredContext {
                version: Some("1"),
                config: wrong_config.as_object()
            },
            context
        )
        .await
        .is_err()
    );
    let saved_host = host
        .grant
        .as_mut()
        .unwrap()
        .private
        .as_mut()
        .unwrap()
        .host
        .take();
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, context)
            .await
            .is_err()
    );
    host.grant.as_mut().unwrap().private.as_mut().unwrap().host = saved_host;
    let pin = host.grant.as_mut().unwrap().pinned.as_mut().unwrap();
    let original_revision = std::mem::replace(&mut pin.definition_revision, "stale".into());
    assert!(
        host.execute_for_step("noko/private-workflow", &request, authored, context)
            .await
            .is_err()
    );
    host.grant
        .as_mut()
        .unwrap()
        .pinned
        .as_mut()
        .unwrap()
        .definition_revision = original_revision;
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let fixture = Arc::new(RunnerFixture(Arc::new(host)));
    let definition = noko_workflow::model::WorkflowDefinition::materialize(bundle.workflow.clone())
        .unwrap()
        .with_source_pin(source);
    let plugins = noko_workflow::validate::PluginCatalog {
        allowed: [noko_workflow::model::PluginId::new("noko/private-workflow").unwrap()].into(),
    };
    let validation = noko_workflow::validate::ValidationContext {
        catalog: &plugins,
        actions: &[],
    };
    let preflight = || noko_runner::preflight::PreflightRequest {
        definition: definition.clone(),
        payloads: &bundle.node_payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runner = noko_runner::runner::WorkflowRunner::default();
    let validated = runner.prepare(preflight(), &validation).unwrap().workflow;
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let driver = noko_runner::dispatch::driver::DispatchDriver {
        workflow: Arc::new(validated),
        nodes: [(
            NodeId::new("node").unwrap(),
            noko_runner::dispatch::driver::DispatchNode::Plugin {
                input: Value::Null,
                attachments: vec![],
            },
        )]
        .into(),
        monitored: fixture.clone(),
        output: fixture.clone(),
        clock: clock.clone(),
        plugin_resolver: None,
        plugin_executor: Some(fixture.clone()),
        projector: fixture.clone(),
        distributed: None,
    };
    let owned = RunnerStore {
        store: fixture.0.store.as_ref().unwrap().clone(),
        admission,
        witness: json!({"instance":null,"definition":document.runtime.workflow,"payloads":document.runtime.node_payloads}),
    };
    let runtime = noko_runner::runner::execution::SequentialRun {
        store: &owned,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let completed = runner
        .run_sequential(
            preflight(),
            &validation,
            SessionId::new("runner").unwrap(),
            &runtime,
        )
        .await
        .unwrap();
    assert_eq!(completed.status, SessionStatus::Completed);
    assert_eq!(
        completed.executions[0].accepted_output.as_ref().unwrap()["rootOutput"],
        json!({"ok":true})
    );
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    block.store(true, Ordering::SeqCst);
    let cancel = CancellationToken::new();
    let runtime = noko_runner::runner::execution::SequentialRun {
        store: &owned,
        clock: runtime.clock.clone(),
        driver: &driver,
        observers: &[],
        cancel: cancel.clone(),
        default_step_timeout_ms: None,
    };
    let run = runner.run_sequential(
        preflight(),
        &validation,
        SessionId::new("cancelled-runner").unwrap(),
        &runtime,
    );
    tokio::pin!(run);
    tokio::select! {
        () = started.notified() => {},
        result = &mut run => panic!("runner finished before cancellation: {result:?}"),
    }
    cancel.cancel();
    let _ = tokio::time::timeout(Duration::from_secs(2), &mut run)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), stopped.notified())
        .await
        .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 3);
}

struct RunnerFixture(Arc<WorkflowOpsExecutor>);
impl noko_session::PluginExecutor for RunnerFixture {
    fn execute<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(unauthorized()) })
    }
    fn execute_for_step<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.0
            .execute_for_step("noko/private-workflow", request, authored, context)
    }
}
impl noko_session::AttachmentProjector for RunnerFixture {
    fn project(
        &self,
        _: &noko_session::Attachment,
    ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
        unreachable!()
    }
}
impl noko_runner::runner::dispatch::MonitoredOutput for RunnerFixture {
    fn validate_and_stage(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        output: Value,
    ) -> Result<noko_runner::runner::execution::StagedStepOutput, String> {
        Ok(noko_runner::runner::execution::StagedStepOutput {
            accepted_output: output,
            pending_route_publication: Value::Null,
        })
    }
    fn publish(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
impl noko_runner::runner::execution::StepExecutionDriver for RunnerFixture {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a noko_workflow::validate::ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<
                        noko_runner::runner::execution::StagedStepOutput,
                        noko_runner::runner::execution::StepFailure,
                    >,
                > + Send
                + 'a,
        >,
    > {
        unreachable!()
    }
    fn publish(
        &self,
        _: &noko_workflow::validate::ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}
struct RunnerStore {
    store: Arc<noko_store_sqlite::SqliteStore>,
    admission: Value,
    witness: Value,
}
impl noko_session::SessionStore for RunnerStore {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, noko_session::StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), noko_session::StoreError> {
        let mut snapshot = snapshot.clone();
        snapshot.metadata = json!({"_nokoRecoveryWitness": self.witness});
        match self.store.load(&snapshot.session_id) {
            Err(noko_session::StoreError::NotFound) => {
                self.store.create_owned_snapshot_with_admission(
                    &snapshot,
                    "owner",
                    "example",
                    &self.admission,
                )
            }
            _ => self.store.save(&snapshot),
        }
    }
}
