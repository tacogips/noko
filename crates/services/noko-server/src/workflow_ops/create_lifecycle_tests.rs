use super::*;
use crate::workflow_ops::nested::ChildDriverFactory;
use noko_runner::dispatch::{
    AttemptExecutionContext, LegacyTeardownHook, LegacyTeardownPolicy, MonitoredNodeAdapter,
};
use noko_runner::runner::dispatch::{MonitoredDriver, MonitoredKind};
use noko_session::{AdapterFuture, NestedInvocationStore, NodeOutcome, NodePayload};
use noko_sqlitex::turso::params;
use std::time::Duration;

#[derive(Clone, Copy)]
enum Mode {
    Cooperative,
    Noncooperative,
    Unverified,
}
struct Adapter(Mode);
struct Proof(bool);
impl LegacyTeardownHook for Proof {
    fn stop_and_wait<'a>(&'a self, _: &'a AttemptExecutionContext) -> AdapterFuture<'a, ()> {
        Box::pin(async move {
            if self.0 {
                Ok(())
            } else {
                Err(AdapterError("unverified".into()))
            }
        })
    }
}
impl MonitoredNodeAdapter for Adapter {
    fn execute_monitored<'a>(
        &'a self,
        _: &'a NodePayload,
        ctx: &'a AttemptExecutionContext,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            match self.0 {
                Mode::Cooperative => ctx.cancel.cancelled().await,
                Mode::Noncooperative => std::future::pending().await,
                Mode::Unverified => {}
            }
            Err(AdapterError("stopped".into()))
        })
    }
    fn teardown_policy(&self) -> LegacyTeardownPolicy {
        LegacyTeardownPolicy::MonitoredVerifiedBy(Arc::new(Proof(!matches!(
            self.0,
            Mode::Unverified
        ))))
    }
}
struct Factory {
    clock: Arc<dyn noko_clock::Clock>,
    mode: Mode,
}
impl ChildDriverFactory for Factory {
    fn build(
        &self,
        workflow: &noko_workflow::validate::ValidatedWorkflow,
        payloads: &noko_workflow::validate::NodePayloads,
        deadline: chrono::DateTime<chrono::Utc>,
        teardown_timeout: Duration,
    ) -> Result<MonitoredDriver, AdapterError> {
        let mut driver = SyntheticFactory {
            clock: self.clock.clone(),
            hang: None,
        }
        .build(workflow, payloads, deadline, teardown_timeout)?;
        for config in driver.nodes.values_mut() {
            config.kind = MonitoredKind::Agent {
                adapter: Arc::new(Adapter(self.mode)),
                force_read_only: true,
            };
        }
        Ok(driver)
    }
}

async fn lifecycle(mode: Mode) {
    let temp = tempfile::tempdir().unwrap();
    fs::set_permissions(temp.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let base = temp.path().canonicalize().unwrap();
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
    fs::create_dir(base.join("home")).unwrap();
    fs::create_dir(base.join("project")).unwrap();
    let registry =
        || MutableRegistry::with_history_home(root.clone(), base.clone(), base.join("home"));
    let service = RegistryService::with_catalog(
        registry(),
        Catalog::new(base.join("project"), base.clone(), registry()),
    );
    let store = SqliteStore::from_database(schema::open(&base).unwrap());
    let now = chrono::Utc::now();
    let parent_id = SessionId::new("parent").unwrap();
    let workflow = WorkflowId::new("parent-workflow").unwrap();
    let execution = ExecutionId::new("parent-execution").unwrap();
    let parent = SessionSnapshot {
        session_id: parent_id.clone(),
        root_session_id: parent_id.clone(),
        parent_session_id: None,
        workflow_id: workflow.clone(),
        status: SessionStatus::Running,
        failure_kind: None,
        current_step_id: Some(StepId::new("s").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![StepExecution {
            execution_id: execution.clone(),
            step_id: StepId::new("s").unwrap(),
            node_id: NodeId::new("n").unwrap(),
            attempt: 1,
            status: ExecutionStatus::Running,
            failure_kind: None,
            failure_reason: None,
            input_snapshot: json!({}),
            accepted_output: None,
            output_digest: None,
            started_at: now,
            completed_at: None,
            tokens: 0,
            cost: 0,
            duration_ms: 0,
            backend: None,
            metadata: json!({}),
        }],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .create_owned_snapshot_with_admission(&parent, "owner", workflow.as_str(), &json!({}))
        .unwrap();
    let identity = PluginExecutionIdentity {
        workflow_execution_id: parent_id,
        step_execution_id: execution,
        attempt: std::num::NonZeroU32::new(1).unwrap(),
        predecessors: vec![],
    };
    let grant = WorkflowOpsGrant {
        owner: "owner".into(),
        workflow_id: workflow.clone(),
        pinned: None,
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
    let ceiling = ScopeSet::new([ID]).unwrap();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let runner = WorkflowRunner::default();
    let lock = tokio::sync::Mutex::new(());
    let clock: Arc<dyn noko_clock::Clock> = Arc::new(noko_clock::SystemClock);
    let factory = Factory {
        clock: clock.clone(),
        mode,
    };
    let launcher = NestedWorkflowLauncher {
        store: &store,
        runner: &runner,
        driver_factory: &factory,
        backend: "synthetic",
        model: "test",
        timeout: Duration::from_millis(30),
        clock,
        lock: &lock,
        cancel: CancellationToken::new(),
        max_steps: 2,
    };
    let call = || CreateInvocation {
        grant: &grant,
        ceiling: &ceiling,
        owner: "owner",
        workflow: &workflow,
        identity: &identity,
        prompt: "hello",
        backend: "synthetic",
        model: "test",
        cancel: launcher.cancel.clone(),
        validation: &validation,
    };
    let start = std::time::Instant::now();
    let result = execute(
        &service,
        &registry(),
        &Generate { mode: "ok" },
        &launcher,
        call(),
    )
    .await;
    let key = noko_session::InvocationKey::derive(
        &identity.workflow_execution_id,
        &identity.step_execution_id,
        "workflow-create-register-run:1",
    );
    let invocation = store.load(&key).unwrap().unwrap();
    let child = invocation.reservation.child_session_id.clone();
    let snapshot = store
        .load_owned_snapshot(&child, "owner")
        .unwrap()
        .unwrap()
        .1;
    if matches!(mode, Mode::Cooperative) {
        assert_eq!(result.unwrap()["generatedReceipt"]["status"], "failed");
        assert!(!invocation.is_fenced());
        assert!(snapshot.status.is_terminal());
    } else {
        assert!(result.is_err());
        assert!(invocation.is_fenced());
        assert!(!snapshot.status.is_terminal());
        let (phase, unsettled): (String, i64) = store.immediate_transaction(|tx| {
            let phase = tx.connection().query_row("SELECT phase FROM workflow_session_claims WHERE session_id=?1", params![child.as_str()], |row| row.get(0)).unwrap();
            let unsettled = tx.connection().query_row("SELECT count(*) FROM workflow_attempt_proofs WHERE session_id=?1 AND settled=0", params![child.as_str()], |row| row.get(0)).unwrap();
            Ok((phase, unsettled))
        }).unwrap();
        assert_eq!(phase, "active");
        assert_eq!(unsettled, 1);
        assert!(
            execute(
                &service,
                &registry(),
                &Generate { mode: "ok" },
                &launcher,
                call()
            )
            .await
            .is_err()
        );
    }
    if matches!(mode, Mode::Noncooperative) {
        assert!(start.elapsed() < Duration::from_secs(35));
    }
}

#[tokio::test]
async fn cooperative_timeout_records_verified_failure() {
    lifecycle(Mode::Cooperative).await;
}
#[tokio::test]
async fn noncooperative_timeout_fences_active_claim() {
    lifecycle(Mode::Noncooperative).await;
}
#[tokio::test]
async fn unverified_teardown_fences_active_claim() {
    lifecycle(Mode::Unverified).await;
}
