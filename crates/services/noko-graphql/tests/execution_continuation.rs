#![cfg(unix)]

type Principal = noko_graphql::execution::ExecutionPrincipal;

#[path = "execution_launch/resume_fixture_support.rs"]
mod resume_fixture_support;
use noko_clock::{Clock, SystemClock};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionFactory, ExecutionPrincipal, ExecutionProvider,
        ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow,
    },
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{dispatch::MonitoredOutput, execution::StagedStepOutput},
};
use noko_session::{
    Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, SessionStore, StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{Arc, Mutex},
};
use tokio::sync::oneshot;

struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}
fn principal(id: &str) -> Principal {
    ExecutionPrincipal::for_test(id, Scope::Operate, true)
}
fn input() -> ExecuteWorkflowInput {
    ExecuteWorkflowInput {
        topic: None,
        workflow_name: "trusted".into(),
        runtime_variables: Some(
            noko_graphql::registry::WorkflowJsonObject::new(json!({"answer":42})).unwrap(),
        ),
        instance_identity: None,
        node_patch: None,
        max_steps: Some(2),
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    }
}

struct Fixture {
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    provider: SqliteExecutionProvider,
    snapshot: SessionSnapshot,
    factory: Arc<resume_fixture_support::FixtureFactory>,
    registry: Arc<noko_retention::exec_lock::SessionExecutionLockRegistry>,
}
impl Fixture {
    async fn new() -> Self {
        use noko_retention::exec_lock::SessionExecutionLockRegistry;
        use noko_runner::runner::execution::StepExecutionDriver;
        let root = std::env::temp_dir().join(format!("noko-continuation-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let locks = root.join("locks");
        std::fs::create_dir(&locks).unwrap();
        let registry = Arc::new(SessionExecutionLockRegistry::new(
            noko_fsafe::Root::open(&locks, true, None).unwrap(),
            root.join("runtime-message-log.sqlite"),
        ));
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let clock: Arc<dyn Clock> = Arc::new(SystemClock);
        let driver: Arc<dyn StepExecutionDriver> = Arc::new(resume_fixture_support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
        let factory = Arc::new(resume_fixture_support::FixtureFactory {
            driver,
            clock,
            local: false,
        });
        let provider =
            resume_fixture_support::provider(store.clone(), factory.clone(), registry.clone());
        let mut request = input();
        request.max_steps = Some(3);
        let seed = provider
            .execute_workflow(&principal("owner"), request)
            .await
            .unwrap();
        let loaded = store
            .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
            .unwrap()
            .unwrap();
        let snapshot = resume_fixture_support::suspend(
            &store,
            &registry,
            &factory,
            loaded.snapshot,
            &loaded.admission.unwrap(),
        )
        .await;
        Self {
            root,
            store,
            provider,
            snapshot,
            factory,
            registry,
        }
    }
    fn request(&self, payload: Value) -> noko_graphql::execution::ContinueSessionInput {
        noko_graphql::execution::ContinueSessionInput {
            workflow_id: "fixture".into(),
            session_id: self.snapshot.session_id.to_string(),
            input: noko_graphql::registry::WorkflowJsonObject::new(payload).unwrap(),
        }
    }
    fn append(&self, payload: Value) {
        use noko_session::{
            CommunicationId, MessageDeliveryKind, MessageLifecycleStatus, WorkflowMessage,
        };
        let anchor = self.snapshot.executions.last().unwrap();
        let target = self.snapshot.current_step_id.as_ref().unwrap();
        let digest = noko_runner::runner::rerun::history::commitment(&json!([
            self.snapshot.session_id,
            target,
            anchor.execution_id,
            payload
        ]));
        let message = WorkflowMessage {
            communication_id: CommunicationId::new(format!("continuation-{}", &digest[..32]))
                .unwrap(),
            from_step_id: anchor.step_id.clone(),
            to_step_id: target.clone(),
            source_step_execution_id: anchor.execution_id.clone(),
            lifecycle_status: MessageLifecycleStatus::Delivered,
            delivery_kind: MessageDeliveryKind::Direct,
            payload: json!({"continuation":payload}),
            created_order: self
                .snapshot
                .messages
                .iter()
                .map(|message| message.created_order)
                .max()
                .unwrap_or(0)
                + 1,
            created_at: SystemClock.now(),
            transition_condition: None,
        };
        self.store
            .append_continuation_message(
                &self.snapshot.session_id,
                "owner",
                &self.snapshot,
                &message,
            )
            .unwrap();
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

#[tokio::test]
async fn continue_is_idempotent_after_crash_before_resume() {
    let mut fixture = Fixture::new().await;
    let projection = Arc::new(ProjectionFactory(fixture.factory.clone()));
    let provider = SqliteExecutionProvider::new(
        fixture.store.clone(),
        projection.clone(),
        fixture.factory.clock.clone(),
    )
    .with_execution_locks(fixture.registry.clone());
    let mut request = input();
    request.max_steps = Some(3);
    let seed = provider
        .execute_workflow(&principal("owner"), request)
        .await
        .unwrap();
    let original = fixture
        .store
        .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    fixture.snapshot = suspend_projection(
        &fixture,
        &projection,
        original.snapshot,
        &original.admission.unwrap(),
    )
    .await;
    fixture.provider = provider;
    let payload = json!({"answer":42});
    fixture.append(payload.clone());
    let restarted = SqliteExecutionProvider::new(
        fixture.store.clone(),
        projection,
        fixture.factory.clock.clone(),
    )
    .with_execution_locks(fixture.registry.clone());
    let old = std::mem::replace(&mut fixture.provider, restarted);
    drop(old);
    fixture
        .provider
        .continue_session(&principal("owner"), fixture.request(payload.clone()))
        .await
        .unwrap();
    let snapshot = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    let messages: Vec<_> = snapshot
        .messages
        .iter()
        .filter(|m| m.communication_id.as_str().starts_with("continuation-"))
        .collect();
    assert_eq!(messages.len(), 1);
    assert_eq!(messages[0].payload, json!({"continuation":payload}));
    assert_eq!(snapshot.status, SessionStatus::Completed);
    let resumed = snapshot
        .executions
        .iter()
        .find(|execution| execution.step_id.as_str() == "start")
        .unwrap();
    assert!(
        resumed
            .accepted_output
            .as_ref()
            .unwrap()
            .to_string()
            .contains(&serde_json::to_string(&payload).unwrap())
    );
}

#[tokio::test]
async fn continue_again_after_target_execution_is_not_pending() {
    let mut fixture = Fixture::new().await;
    fixture
        .provider
        .continue_session(&principal("owner"), fixture.request(json!({"answer":1})))
        .await
        .unwrap();
    let mut resumed = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    assert_eq!(resumed.status, SessionStatus::Completed);
    assert!(
        resumed
            .executions
            .iter()
            .any(|execution| execution.step_id.as_str() == "start")
    );
    // Model the next suspension at the same step after the first delivery ran.
    resumed.status = SessionStatus::Suspended;
    resumed.current_step_id = Some(StepId::new("start").unwrap());
    fixture.store.save(&resumed).unwrap();
    fixture.snapshot = resumed;
    fixture.append(json!({"answer":2}));
    let snapshot = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    let messages: Vec<_> = snapshot
        .messages
        .iter()
        .filter(|message| {
            message
                .communication_id
                .as_str()
                .starts_with("continuation-")
        })
        .collect();
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[1].payload, json!({"continuation":{"answer":2}}));
}

#[tokio::test]
async fn continue_rejects_conflicting_pending_payload() {
    let fixture = Fixture::new().await;
    fixture.append(json!({"answer":1}));
    let error = fixture
        .provider
        .continue_session(&principal("owner"), fixture.request(json!({"answer":2})))
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "CONTINUATION_PENDING");
}

#[tokio::test]
async fn continue_empty_input_is_plain_resume() {
    let fixture = Fixture::new().await;
    fixture
        .provider
        .continue_session(&principal("owner"), fixture.request(json!({})))
        .await
        .unwrap();
    let snapshot = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    assert!(
        !snapshot
            .messages
            .iter()
            .any(|m| m.communication_id.as_str().starts_with("continuation-"))
    );
    assert_eq!(snapshot.status, SessionStatus::Completed);
}

struct UnsupportedFactory(Arc<resume_fixture_support::FixtureFactory>);
impl ExecutionFactory for UnsupportedFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        self.0.resolve(name, instance)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = self.0.driver(workflow, payloads)?;
        driver.nodes.insert(
            NodeId::new("start").unwrap(),
            DispatchNode::Sleep {
                deadline: self.0.clock.now(),
            },
        );
        Ok(driver)
    }
}
#[tokio::test]
async fn continue_rejects_unsupported_target_route() {
    let fixture = Fixture::new().await;
    let provider = SqliteExecutionProvider::new(
        fixture.store.clone(),
        Arc::new(UnsupportedFactory(fixture.factory.clone())),
        fixture.factory.clock.clone(),
    )
    .with_execution_locks(fixture.registry.clone());
    let error = provider
        .continue_session(&principal("owner"), fixture.request(json!({"answer":42})))
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "CONTINUATION_UNSUPPORTED");
    assert_eq!(
        fixture.store.load(&fixture.snapshot.session_id).unwrap(),
        fixture.snapshot
    );
}

#[tokio::test]
async fn rerun_after_continuation_behaviour() {
    use noko_graphql::execution::RerunSessionInput;
    let fixture = Fixture::new().await;
    fixture
        .provider
        .continue_session(&principal("owner"), fixture.request(json!({"answer":42})))
        .await
        .unwrap();
    let source = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    let result = fixture
        .provider
        .rerun_session(
            &principal("owner"),
            RerunSessionInput {
                workflow_id: "fixture".into(),
                session_id: source.session_id.to_string(),
                step_id: "start".into(),
                manager_session_id: None,
            },
        )
        .await;
    // Rerun fails closed when this delivered continuation is in the source inbox.
    assert_eq!(result.err().unwrap().code, "SESSION_CONTROL_UNAVAILABLE");
    assert_eq!(fixture.store.load(&source.session_id).unwrap(), source);
}

struct ProjectionFactory(Arc<resume_fixture_support::FixtureFactory>);
impl ExecutionFactory for ProjectionFactory {
    fn resolve(
        &self,
        name: &str,
        instance: Option<&str>,
    ) -> Result<TrustedWorkflow, ExecutionRejection> {
        let mut trusted = self.0.resolve(name, instance)?;
        trusted.definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
            "id":"fixture", "nodes":[{"id":"prelude","kind":"projection"},{"id":"start","kind":"projection"},{"id":"wait","kind":"projection"}],
            "transitions":[{"fromStepId":"prelude","target":{"kind":"local","toStepId":"start"}},{"fromStepId":"start","target":{"kind":"local","toStepId":"wait"}}]
        })).unwrap()).unwrap();
        Ok(trusted)
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        payloads: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        let mut driver = self.0.driver(workflow, payloads)?;
        for node in driver.nodes.values_mut() {
            *node = DispatchNode::Projection;
        }
        Ok(driver)
    }
}
#[tokio::test]
async fn continue_delivers_payload_to_resumed_step() {
    let fixture = Fixture::new().await;
    let provider = SqliteExecutionProvider::new(
        fixture.store.clone(),
        Arc::new(ProjectionFactory(fixture.factory.clone())),
        fixture.factory.clock.clone(),
    )
    .with_execution_locks(fixture.registry.clone());
    let mut request = input();
    request.max_steps = Some(3);
    let seed = provider
        .execute_workflow(&principal("owner"), request)
        .await
        .unwrap();
    let original = fixture
        .store
        .load_owned_snapshot_with_admission(&SessionId::new(seed.session_id).unwrap(), "owner")
        .unwrap()
        .unwrap();
    let snapshot = suspend_projection(
        &fixture,
        &ProjectionFactory(fixture.factory.clone()),
        original.snapshot,
        &original.admission.unwrap(),
    )
    .await;
    let id = snapshot.session_id;
    let payload = json!({"answer":42});
    let outcome = provider
        .continue_session(
            &principal("owner"),
            noko_graphql::execution::ContinueSessionInput {
                workflow_id: "fixture".into(),
                session_id: id.to_string(),
                input: noko_graphql::registry::WorkflowJsonObject::new(payload.clone()).unwrap(),
            },
        )
        .await;
    outcome.unwrap();
    let resumed = fixture.store.load(&id).unwrap();
    let output = resumed
        .executions
        .iter()
        .find(|execution| execution.step_id.as_str() == "start")
        .unwrap()
        .accepted_output
        .as_ref()
        .unwrap();
    assert!(
        output
            .to_string()
            .contains(&serde_json::to_string(&payload).unwrap())
    );
}

async fn suspend_projection(
    fixture: &Fixture,
    factory: &ProjectionFactory,
    mut initial: SessionSnapshot,
    admission: &Value,
) -> SessionSnapshot {
    use noko_runner::{
        preflight::PreflightRequest,
        runner::{
            WorkflowRunner,
            execution::{SequentialRun, StepExecutionDriver, StepFailure, SuspensionBoundary},
        },
    };
    use noko_session::{ClaimedSessionStore, ExecutionId, StoreError};
    use noko_store_sqlite::attempt_proof::{self, ClaimedStore};
    use noko_workflow::validate::{DefaultValidator, ValidationContext};
    use std::{future::Future, pin::Pin};
    use tokio_util::sync::CancellationToken;
    struct Witness<'a> {
        driver: DispatchDriver,
        store: &'a SqliteStore,
    }
    impl StepExecutionDriver for Witness<'_> {
        fn history_input(&self, step: &ValidatedStep, snapshot: &SessionSnapshot) -> Option<Value> {
            self.driver.history_input(step, snapshot)
        }
        fn execute_and_validate<'a>(
            &'a self,
            step: &'a ValidatedStep,
            snapshot: &'a SessionSnapshot,
            execution: &'a ExecutionId,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Box::pin(async move {
                self.store
                    .record_execution_route(&snapshot.session_id, "owner", execution, None)
                    .map_err(|e| StepFailure::from(e.to_string()))?;
                self.driver
                    .execute_and_validate(step, snapshot, execution, cancel)
                    .await
            })
        }
        fn execute_claimed_owned<'a>(
            &'a self,
            step: &'a ValidatedStep,
            snapshot: &'a SessionSnapshot,
            execution: &'a ExecutionId,
            cancel: CancellationToken,
            owned: Option<&'a noko_runner::runner::execution::OwnedPluginExecution>,
            claim: Option<&'a dyn ClaimedSessionStore>,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Box::pin(async move {
                claim
                    .ok_or_else(|| StepFailure::from("missing claim".to_owned()))?
                    .record_route(snapshot, execution, "noko:projection:v1")
                    .map_err(|error| StepFailure::from(error.to_string()))?;
                self.driver
                    .execute_owned(step, snapshot, execution, cancel, owned)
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
    let id = SessionId::new(uuid::Uuid::new_v4().to_string()).unwrap();
    initial.session_id = id.clone();
    initial.root_session_id = id.clone();
    initial.status = SessionStatus::Created;
    initial.current_step_id = Some(StepId::new("prelude").unwrap());
    initial.executions.clear();
    initial.messages.clear();
    let _lock = fixture.registry.acquire(id.as_str(), false).unwrap();
    attempt_proof::create_claimed(
        &fixture.store,
        &initial,
        "owner",
        "trusted",
        admission,
        "initial",
    )
    .unwrap();
    let claim = ClaimedStore::bind(&fixture.store, &initial, "owner", "initial").unwrap();
    let trusted = factory.resolve("trusted", None).unwrap();
    let context = ValidationContext {
        catalog: &trusted.catalog,
        actions: &trusted.actions,
    };
    let workflow = DefaultValidator
        .validate_with_payloads(trusted.definition.clone(), &trusted.payloads, &context)
        .unwrap();
    let witness = Witness {
        driver: factory.driver(&workflow, &trusted.payloads).unwrap(),
        store: &fixture.store,
    };
    let request = PreflightRequest {
        definition: trusted.definition,
        payloads: &trusted.payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(3),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runtime = SequentialRun {
        store: &*fixture.store,
        clock: factory.0.clock.clone(),
        driver: &witness,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    WorkflowRunner::default()
        .run_sequential_claimed_fresh_suspendable(
            request,
            &context,
            initial,
            &runtime,
            &*fixture.store,
            &claim,
            &Boundary(&claim),
        )
        .await
        .unwrap()
}

#[tokio::test]
async fn resume_and_continue_of_a_completed_session_report_it_unchanged() {
    let fixture = Fixture::new().await;
    let owner = principal("owner");
    fixture
        .provider
        .continue_session(&owner, fixture.request(json!({})))
        .await
        .unwrap();
    let completed = fixture.store.load(&fixture.snapshot.session_id).unwrap();
    assert_eq!(completed.status, SessionStatus::Completed);

    let resumed = fixture
        .provider
        .resume_session(
            &owner,
            noko_graphql::execution::ResumeSessionInput {
                workflow_id: "fixture".into(),
                session_id: fixture.snapshot.session_id.to_string(),
                manager_session_id: None,
            },
        )
        .await
        .unwrap();
    assert!(resumed.result.accepted);
    assert_eq!(resumed.status.as_deref(), Some("completed"));

    let empty = fixture
        .provider
        .continue_session(&owner, fixture.request(json!({})))
        .await
        .unwrap();
    assert!(empty.accepted);
    assert_eq!(empty.status, "completed");

    let with_input = fixture
        .provider
        .continue_session(&owner, fixture.request(json!({"answer": 1})))
        .await
        .unwrap();
    assert!(!with_input.accepted);
    assert_eq!(with_input.status, "completed");
    assert!(with_input.diagnostics[0].contains("not delivered"));

    assert_eq!(
        fixture.store.load(&fixture.snapshot.session_id).unwrap(),
        completed
    );
    assert!(
        fixture
            .provider
            .resume_session(
                &principal("other"),
                noko_graphql::execution::ResumeSessionInput {
                    workflow_id: "fixture".into(),
                    session_id: fixture.snapshot.session_id.to_string(),
                    manager_session_id: None,
                },
            )
            .await
            .is_err()
    );
}
