use super::*;
use noko_adapter::command_result::CommandLifecycle;
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
        SqliteExecutionProvider,
    },
};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
    SystemProcessRunner,
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::{
    dispatch::MonitoredOutput,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_server::builtin_execution::{
    CommandGrant, CommandPorts, InlineCatalogFactory, InlineDispatchPorts, ServerNativeHost,
    catalog_execution_factory,
};
use noko_session::{
    Attachment, AttachmentProjector, ExecutionId, FailureKind, ProjectedAttachment,
    ProjectionError, SessionId, SessionSnapshot, SessionStore, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_workflow::{
    model::{PluginId, StepId},
    validate::{PluginCatalog, ValidatedStep},
};
use std::{
    os::unix::fs::PermissionsExt,
    sync::atomic::{AtomicBool, Ordering},
};

struct Fixture;
impl AttachmentProjector for Fixture {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
impl MonitoredOutput for Fixture {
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
        unreachable!()
    }
}
#[derive(Default)]
struct Synthetic {
    cancelled: AtomicBool,
}
impl ProcessRunner for Synthetic {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        unreachable!()
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            assert!(!spec.inherit_env);
            let deadline = spec.deadline.expect("host timeout must reach the runner");
            assert!(deadline <= chrono::Utc::now() + chrono::Duration::seconds(2));
            cancel.cancelled().await;
            self.cancelled.store(true, Ordering::SeqCst);
            ProcessReport {
                result: Err(ProcrunError::Cancelled),
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn catalog_command_deadline_cancels_and_settles_process() {
    catalog_command_deadline(false).await;
}

#[tokio::test]
async fn catalog_command_deadline_reaps_real_process_group() {
    catalog_command_deadline(true).await;
}

async fn catalog_command_deadline(real_process: bool) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let (executable, arguments, timeout_ms) = if real_process {
        let script = r#"
/bin/sleep 10 &
child=$!
trap 'wait "$child"; exit 143' TERM
printf '%s %s\n' "$$" "$child" > process-ids
wait "$child"
"#;
        (
            std::fs::canonicalize("/bin/sh").unwrap(),
            vec!["-c", script],
            1500,
        )
    } else {
        let executable = root.join("synthetic-executable");
        std::fs::write(&executable, b"fixture").unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        (executable, vec![], 25)
    };
    let workflow_dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&workflow_dir).unwrap();
    std::fs::write(workflow_dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/command-result", "version":"1", "config":{"executable":executable, "arguments":arguments}}],
        "steps":[{"id":"s", "nodeId":"n", "timeoutMs":timeout_ms}]
    })).unwrap()).unwrap();
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/locks")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/transactions")).unwrap();
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("temporary")).unwrap();
    let catalog = Arc::new(Catalog::new(
        project,
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let origin = catalog
        .resolve(&WorkflowQuery {
            scope: WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let wid = WorkflowId::new("fixture").unwrap();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock = Arc::new(SystemClock);
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("fixture".into(), (origin.clone(), wid.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/command-result").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Fixture),
            monitored_factory: None,
            output: Arc::new(Fixture),
            projector: Arc::new(Fixture),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let synthetic = Arc::new(Synthetic::default());
    let runner: Arc<dyn ProcessRunner> = if real_process {
        Arc::new(SystemProcessRunner)
    } else {
        synthetic.clone()
    };
    let mut config = ports(root.clone(), store.clone());
    config.timeout = Duration::from_secs(2);
    config.grants.insert(
        (origin, wid),
        WorkflowGrants {
            command: Some(CommandGrant {
                executables: [executable].into(),
                working_roots: vec![root.clone()],
                base_directory: root.clone(),
                env_allowlist: Default::default(),
                allow_templated_arguments: false,
                timeout_ceiling: Duration::from_secs(5),
                weight: 1,
            }),
            ..Default::default()
        },
    );
    config.command = Some(CommandPorts {
        runner,
        pool: Arc::new(
            noko_sandbox::AdmissionPool::new(
                &root.join("admission"),
                1,
                Duration::from_secs(5),
                Duration::ZERO,
            )
            .unwrap(),
        ),
        lifecycle: Arc::new(CommandLifecycle::default()),
    });
    assert!(
        inline.resolve("fixture", None).is_ok(),
        "catalog resolution failed"
    );
    let factory = catalog_execution_factory(
        inline,
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        config,
    )
    .unwrap();
    let provider = SqliteExecutionProvider::new(store.clone(), factory, clock);
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: "fixture".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: Some(1),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: Some(100),
        bot_id: None,
        stall_recovery: None,
    };
    let outcome = provider.execute_workflow(&principal, input).await;
    if real_process {
        let identities = std::fs::read_to_string(root.join("process-ids"))
            .expect("real command must reach its descendant startup");
        let pids: Vec<_> = identities
            .split_whitespace()
            .map(|pid| rustix::process::Pid::from_raw(pid.parse().unwrap()).unwrap())
            .collect();
        assert_eq!(pids.len(), 2);
        assert_ne!(pids[0], pids[1]);
        for pid in pids {
            assert_eq!(
                rustix::process::test_kill_process(pid),
                Err(rustix::io::Errno::SRCH),
                "a catalog command process remained live after settlement"
            );
        }
    } else {
        assert!(
            synthetic.cancelled.load(Ordering::SeqCst),
            "process was not cancelled; result: {:?}",
            outcome.as_ref().err()
        );
    }
    assert_eq!(outcome.err().unwrap().code, "EXECUTION_FAILED");
    let id: String = store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT session_id FROM workflow_execution_owners WHERE owner = ?1",
                    params!["owner"],
                    |row| row.get(0),
                )
                .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
        })
        .unwrap();
    let snapshot = store.load(&SessionId::new(id).unwrap()).unwrap();
    assert_eq!(
        snapshot.executions[0].failure_kind,
        Some(FailureKind::NodeTimeout)
    );
}
