use super::*;
use crate::workflow_ops::{PinnedWorkflow, WorkflowOpsExecutor};
use noko_adapter::workflow_plugin::BuiltinWorkflow;
use noko_registry::catalog::{WorkflowQuery, WorkflowScope};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    preflight::PreflightRequest,
    runner::execution::SequentialRun,
};
use noko_session::{
    AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginDispatchContext,
    PluginExecutionRequest, SessionStore, StoreError,
};
use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};

struct Port {
    store: Arc<SqliteStore>,
    service: RegistryService,
    registry: MutableRegistry,
    runner: WorkflowRunner,
    driver: SyntheticFactory,
    plugins: PluginCatalog,
    clock: Arc<dyn noko_clock::Clock>,
    lock: tokio::sync::Mutex<()>,
}
impl HostPort for Port {
    fn resources(&self) -> Resources<'_> {
        Resources {
            service: &self.service,
            registry: &self.registry,
            generator: &Generate { mode: "ok" },
            launcher: NestedWorkflowLauncher {
                store: &self.store,
                runner: &self.runner,
                driver_factory: &self.driver,
                backend: "synthetic",
                model: "test",
                timeout: std::time::Duration::from_secs(5),
                clock: self.clock.clone(),
                lock: &self.lock,
                cancel: CancellationToken::new(),
                max_steps: 2,
            },
            validation: ValidationContext {
                catalog: &self.plugins,
                actions: &[],
            },
        }
    }
}
struct Fallback;
impl BuiltinWorkflow for Fallback {
    fn execute<'a>(
        &'a self,
        _: &'a str,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("fallback".into())) })
    }
}
struct OwnedStore {
    store: Arc<SqliteStore>,
    admission: Value,
}
impl SessionStore for OwnedStore {
    fn load(&self, id: &SessionId) -> Result<SessionSnapshot, StoreError> {
        self.store.load(id)
    }
    fn save(&self, snapshot: &SessionSnapshot) -> Result<(), StoreError> {
        match self.store.load(&snapshot.session_id) {
            Err(StoreError::NotFound) => self.store.create_owned_snapshot_with_admission(
                snapshot,
                "owner",
                "parent-workflow",
                &self.admission,
            ),
            _ => self.store.save(snapshot),
        }
    }
}
struct Fixture {
    host: Arc<WorkflowOpsExecutor>,
    mutation: &'static str,
}
impl noko_session::PluginExecutor for Fixture {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async { Err(AdapterError("unexpected".into())) })
    }
    fn execute_for_step<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            let bad_step = StepId::new("forged").unwrap();
            let bad_workflow = WorkflowId::new("wrong-parent").unwrap();
            let context = PluginDispatchContext {
                step_id: if self.mutation == "step" {
                    &bad_step
                } else {
                    context.step_id
                },
                workflow_id: if self.mutation == "parent" {
                    &bad_workflow
                } else {
                    context.workflow_id
                },
                ..context
            };
            self.host
                .execute_for_step(ID, request, authored, context)
                .await
        })
    }
}
impl noko_session::AttachmentProjector for Fixture {
    fn project(
        &self,
        _: &noko_session::Attachment,
    ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
        unreachable!()
    }
}
impl noko_runner::runner::dispatch::MonitoredOutput for Fixture {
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
        Ok(None)
    }
}
impl StepExecutionDriver for Fixture {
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
        Ok(None)
    }
}

#[tokio::test]
async fn catalog_runner_create_and_denial_matrix() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    fs::set_permissions(&base, fs::Permissions::from_mode(0o700)).unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir_all(root.join("parent-workflow")).unwrap();
    fs::create_dir(base.join("home")).unwrap();
    fs::create_dir(base.join("project")).unwrap();
    fs::write(root.join("parent-workflow/workflow.json"), r#"{"id":"parent-workflow","nodes":[{"id":"n","kind":"plugin","pluginId":"noko/workflow-create-register-run"}],"steps":[{"id":"n","nodeId":"n"}]}"#).unwrap();
    let make_registry =
        || MutableRegistry::with_history_home(root.clone(), base.clone(), base.join("home"));
    let catalog = Arc::new(Catalog::new(
        base.join("project"),
        base.clone(),
        make_registry(),
    ));
    let (_, bundle) = catalog
        .load_resolved(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "parent-workflow".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    let source = bundle.source_pin.clone().unwrap();
    let pin = PinnedWorkflow {
        origin_id: source.origin_id,
        mutable_registry_digest: source.mutable_registry_digest,
        definition_revision: source.definition_revision,
    };
    let admission = json!({"version":3,"workflowSource":{"originId":pin.origin_id,"mutableRegistryDigest":pin.mutable_registry_digest,"definitionRevision":pin.definition_revision}});
    let store = Arc::new(SqliteStore::from_database(schema::open(&base).unwrap()));
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let port = Arc::new(Port {
        store: store.clone(),
        service: RegistryService::with_catalog(
            make_registry(),
            Catalog::new(base.join("project"), base.clone(), make_registry()),
        ),
        registry: make_registry(),
        runner: WorkflowRunner::default(),
        driver: SyntheticFactory {
            clock: clock.clone(),
            hang: None,
        },
        plugins: PluginCatalog::default(),
        clock: clock.clone(),
        lock: tokio::sync::Mutex::new(()),
    });
    for case in ["parent", "step", "stale", "depth", "backend", "success"] {
        let mut grant = WorkflowOpsGrant {
            owner: "owner".into(),
            workflow_id: WorkflowId::new("parent-workflow").unwrap(),
            pinned: Some(pin.clone()),
            allowed: BTreeSet::from([ID.into()]),
            create: Some(CreatePolicy {
                backend_models: BTreeSet::from([("synthetic".into(), "test".into())]),
                id_prefix: "gen".into(),
                max_prompt_bytes: 100,
                host: None,
            }),
            private: None,
            nested_depth_remaining: 1,
        };
        if case == "stale" {
            grant.pinned.as_mut().unwrap().definition_revision = "stale".into();
        }
        if case == "depth" {
            grant.nested_depth_remaining = 0;
        }
        let host = WorkflowOpsExecutor {
            fallback: Arc::new(Fallback),
            grant: Some(grant),
            ceiling: ScopeSet::new([ID]).unwrap(),
            owner: Some("owner".into()),
            origin: Some(pin.origin_id.clone()),
            catalog: Some(catalog.clone()),
            store: Some(store.clone()),
            create_port: Some(port.clone()),
            apply_port: None,
        };
        let fixture = Arc::new(Fixture {
            host: Arc::new(host),
            mutation: case,
        });
        let definition = WorkflowDefinition::materialize(bundle.workflow.clone())
            .unwrap()
            .with_source_pin(bundle.source_pin.clone().unwrap());
        let payloads = &bundle.node_payloads;
        let plugins = PluginCatalog {
            allowed: [PluginId::new(ID).unwrap()].into(),
        };
        let validation = ValidationContext {
            catalog: &plugins,
            actions: &[],
        };
        let preflight = || PreflightRequest {
            definition: definition.clone(),
            payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(1),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        };
        let runner = WorkflowRunner::default();
        let validated = runner.prepare(preflight(), &validation).unwrap().workflow;
        let driver = DispatchDriver { workflow:Arc::new(validated), nodes:[(NodeId::new("n").unwrap(), DispatchNode::Plugin { input:json!({"prompt":"hello","backend":if case == "backend" {"wrong"} else {"synthetic"},"model":"test"}), attachments:vec![] })].into(), monitored:fixture.clone(), output:fixture.clone(), clock:clock.clone(), plugin_resolver:None, plugin_executor:Some(fixture.clone()), projector:fixture.clone(), distributed:None };
        let owned = OwnedStore {
            store: store.clone(),
            admission: admission.clone(),
        };
        let runtime = SequentialRun {
            store: &owned,
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let result = runner
            .run_sequential(
                preflight(),
                &validation,
                SessionId::new(format!("runner-{case}")).unwrap(),
                &runtime,
            )
            .await;
        if case == "success" {
            let result = result.unwrap();
            assert_eq!(result.status, SessionStatus::Completed);
            assert_eq!(
                result.executions[0].accepted_output.as_ref().unwrap()["generatedReceipt"]["status"],
                "completed"
            );
        } else {
            assert!(
                format!("{:?}", result.unwrap_err()).contains("workflow operation unauthorized"),
                "{case}"
            );
            assert!(!fs::read_dir(&root).unwrap().any(|entry| {
                entry
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with("gen-")
            }));
        }
    }
}
