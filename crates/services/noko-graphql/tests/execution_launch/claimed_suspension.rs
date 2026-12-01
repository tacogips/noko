use super::*;
use noko_graphql::execution::{DirectDriverRegistration, ResumeSessionInput};
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{SequentialRun, StepExecutionDriver, StepFailure, SuspensionBoundary},
    },
};
use noko_session::{ClaimedSessionStore, ExecutionId, StoreError};
use noko_store_sqlite::attempt_proof::{self, ClaimedStore};
use noko_workflow::validate::ValidationContext;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Direct;
impl StepExecutionDriver for Direct {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async {
            Ok(StagedStepOutput {
                accepted_output: json!({}),
                pending_route_publication: json!({}),
            })
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "start").then(|| StepId::new("next").unwrap()))
    }
}
struct FactoryDirect {
    driver: Arc<dyn StepExecutionDriver>,
    clock: Arc<dyn Clock>,
}
struct DirectOutput;
impl MonitoredOutput for DirectOutput {
    fn validate_and_stage(
        &self,
        _: &ValidatedStep,
        output: Value,
    ) -> Result<StagedStepOutput, String> {
        Ok(StagedStepOutput {
            accepted_output: output,
            pending_route_publication: json!({}),
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "start").then(|| StepId::new("next").unwrap()))
    }
}
impl ExecutionFactory for FactoryDirect {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        Ok(TrustedWorkflow { name: "trusted".into(), definition: WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"fixture", "nodes":[{"id":"start","kind":"agent"},{"id":"next","kind":"agent"}], "transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"next"}}]})).unwrap()).unwrap(), payloads: NodePayloads::new(), catalog: PluginCatalog::default(), actions: vec![], max_loop_iterations: 0 })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let output: Arc<dyn MonitoredOutput> = Arc::new(DirectOutput);
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([
                (NodeId::new("start").unwrap(), DispatchNode::Monitored),
                (NodeId::new("next").unwrap(), DispatchNode::Monitored),
            ]),
            monitored: self.driver.clone(),
            output,
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: None,
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
struct Witness<'a> {
    driver: &'a dyn StepExecutionDriver,
    store: &'a SqliteStore,
}
impl StepExecutionDriver for Witness<'_> {
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        execution: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.store
                .record_execution_route(&snapshot.session_id, "owner", execution, Some("driver-v1"))
                .map_err(|e| StepFailure::from(e.to_string()))?;
            self.driver
                .execute_and_validate(step, snapshot, execution, cancel)
                .await
        })
    }
    fn publish(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        execution: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        self.driver.publish(step, snapshot, execution)
    }
}
struct Boundary<'a>(&'a ClaimedStore<'a>);
impl SuspensionBoundary for Boundary<'_> {
    fn suspend(
        &self,
        expected: &SessionSnapshot,
        suspended: &SessionSnapshot,
    ) -> Result<bool, StoreError> {
        if expected.executions.is_empty() {
            return Ok(false);
        }
        self.0.release_claimed(expected, suspended)?;
        Ok(true)
    }
}

#[tokio::test]
async fn claimed_runner_suspends_and_graphql_resumes_after_reopen() {
    let root =
        std::env::temp_dir().join(format!("noko-claimed-suspension-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let driver: Arc<dyn StepExecutionDriver> = Arc::new(Direct);
    let factory = Arc::new(FactoryDirect {
        driver: driver.clone(),
        clock: clock.clone(),
    });
    let make_provider = |store: Arc<SqliteStore>| {
        SqliteExecutionProvider::new(store, factory.clone(), clock.clone())
            .with_execution_locks(locks.clone())
            .with_direct_driver(
                DirectDriverRegistration::new("driver-v1".into(), driver.clone()).unwrap(),
            )
    };
    let provider = make_provider(store.clone());
    let seed = provider
        .execute_workflow(&principal("owner"), input())
        .await
        .unwrap();
    let loaded = store
        .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let mut initial = loaded.snapshot;
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    initial.session_id = id.clone();
    initial.root_session_id = id.clone();
    initial.status = SessionStatus::Created;
    initial.current_step_id = Some(StepId::new("start").unwrap());
    initial.executions.clear();
    initial.messages.clear();
    let admission = loaded.admission.unwrap();
    let lock = locks.acquire(id.as_str(), false).unwrap();
    attempt_proof::create_claimed(&store, &initial, "owner", "trusted", &admission, "initial")
        .unwrap();
    let claim = ClaimedStore::bind(&store, &initial, "owner", "initial").unwrap();
    let trusted = factory.resolve("trusted", None).unwrap();
    let validation = ValidationContext {
        catalog: &trusted.catalog,
        actions: &trusted.actions,
    };
    let request = PreflightRequest {
        definition: trusted.definition,
        payloads: &trusted.payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(2),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let witness = Witness {
        driver: driver.as_ref(),
        store: &store,
    };
    let runtime = SequentialRun {
        store: store.as_ref(),
        clock: clock.clone(),
        driver: &witness,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let suspended = WorkflowRunner::default()
        .run_sequential_claimed_fresh_suspendable(
            request,
            &validation,
            initial,
            &runtime,
            store.as_ref(),
            &claim,
            &Boundary(&claim),
        )
        .await
        .unwrap();
    assert_eq!(suspended.status, SessionStatus::Suspended);
    assert_eq!(suspended.executions.len(), 1);
    drop(lock);
    drop(provider);
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let provider = make_provider(store.clone());
    let request = || ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.as_str().into(),
        manager_session_id: None,
    };
    assert!(
        provider
            .resume_session(&principal("other"), request())
            .await
            .is_err()
    );
    let lock = locks.acquire(id.as_str(), false).unwrap();
    assert!(
        provider
            .resume_session(&principal("owner"), request())
            .await
            .is_err()
    );
    drop(lock);
    let result = provider
        .resume_session(&principal("owner"), request())
        .await
        .unwrap();
    assert_eq!(result.status.as_deref(), Some("completed"));
    let resumed = store.load(&id).unwrap();
    assert_eq!(resumed.executions.len(), 2);
    assert_eq!(
        resumed.recovery_lineage.unwrap().source_step_id.as_deref(),
        Some("next")
    );
    drop(provider);
    drop(store);
    drop(locks);
    std::fs::remove_dir_all(root).unwrap();
}
