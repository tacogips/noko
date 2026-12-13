#![cfg(unix)]

use noko_sqlitex::turso::params;
use std::{future::Future, num::NonZeroUsize, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc};

use noko_clock::{FakeClock, InstantUtc, SystemClock};
use noko_graphql::{
    handover::{
        HandoverErrorCode, HandoverHost, HandoverPlacement, HandoverPrincipalPolicy,
        HandoverRuntimeBinding, RuntimeEvidencePublisher, RuntimeHandoverHost,
    },
    registry::RegistryPrincipal,
};
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
    },
};
use noko_session::{
    ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution,
    store::RuntimeTx,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_work::{
    attempt::{Attempt, AttemptEntry, AttemptLaunchMetadata},
    enums::{AttemptState, LaunchPhase, TaskState},
    handover::model::{HandoverContract, HandoverPacket as DurablePacket},
    ids::{AttemptId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    task::Task,
    workstore::{lease, report, schema as work_schema},
};
use noko_workflow::model::WorkflowId;
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

struct Driver;
impl StepExecutionDriver for Driver {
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
        _: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok(None)
    }
}

fn binding() -> HandoverRuntimeBinding {
    HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: "attempt".into(),
        session_id: "session".into(),
        fence: 1,
        host_id: "host".into(),
    }
}
fn actor() -> RegistryPrincipal {
    RegistryPrincipal {
        id: "actor".into(),
        locally_trusted: false,
        authoring: false,
    }
}
fn host() -> RuntimeHandoverHost {
    RuntimeHandoverHost::new(
        vec![HandoverPrincipalPolicy {
            principal_id: "actor".into(),
            tasks: ["task".to_owned()].into_iter().collect(),
            placement: HandoverPlacement {
                host_id: "host".into(),
                traits: vec![],
                backend: None,
                model: None,
            },
        }],
        NonZeroUsize::new(2).unwrap(),
        NonZeroUsize::new(1_000_000).unwrap(),
    )
    .unwrap()
}
fn store() -> (std::path::PathBuf, Arc<SqliteStore>) {
    let root =
        std::env::temp_dir().join(format!("noko-handover-producer-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    (root, store)
}
async fn run(publisher: RuntimeEvidencePublisher) -> Result<SessionSnapshot, impl std::fmt::Debug> {
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"demo", "nodes":[{"id":"n", "kind":"agent"}]}))
                .unwrap(),
        )
        .unwrap(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    publisher
        .run(
            &WorkflowRunner::default(),
            request,
            &context,
            Arc::new(SystemClock),
            &Driver,
            CancellationToken::new(),
        )
        .await
}

#[tokio::test]
async fn committed_runner_snapshot_is_the_only_accepted_evidence() {
    let (root, store) = store();
    store
        .immediate_transaction(|tx| {
            work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
            Ok(())
        })
        .unwrap();
    let host = host();
    let binding = binding();
    let attempt = host
        .register_direct(binding.clone(), Arc::new(Driver))
        .unwrap();
    let publisher = RuntimeEvidencePublisher::new_direct(attempt, binding.clone(), store.clone());
    let snapshot = run(publisher).await.unwrap();
    assert_eq!(store.load(&snapshot.session_id).unwrap(), snapshot);
    assert_eq!(host.verify_report(&actor(), &binding, &snapshot), Ok(()));
    assert_eq!(host.continuation(&actor(), &binding, &snapshot), Ok(None));
    let mut forged = snapshot.clone();
    forged.variables = json!({"forged": true});
    assert_eq!(
        host.verify_report(&actor(), &binding, &forged),
        Err(HandoverErrorCode::Unauthorized)
    );
    let mut foreign = binding.clone();
    foreign.fence += 1;
    assert_eq!(
        host.verify_report(&actor(), &foreign, &snapshot),
        Err(HandoverErrorCode::Unauthorized)
    );
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn failed_runner_snapshot_is_published_as_handover_evidence() {
    struct NextDriver;
    impl StepExecutionDriver for NextDriver {
        fn execute_and_validate<'a>(
            &'a self,
            step: &'a ValidatedStep,
            snapshot: &'a SessionSnapshot,
            execution: &'a ExecutionId,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Driver.execute_and_validate(step, snapshot, execution, cancel)
        }

        fn publish(
            &self,
            _: &ValidatedStep,
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            Ok(Some(StepId::new("next").unwrap()))
        }
    }

    let (root, store) = store();
    store
        .immediate_transaction(|tx| {
            work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
            Ok(())
        })
        .unwrap();
    let host = host();
    let binding = binding();
    let attempt = host
        .register_direct(binding.clone(), Arc::new(NextDriver))
        .unwrap();
    let publisher = RuntimeEvidencePublisher::new_direct(attempt, binding.clone(), store.clone());
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({
        "id":"demo", "nodes":[{"id":"start","kind":"agent"},{"id":"next","kind":"agent"}],
        "steps":[{"id":"start","nodeId":"start","transitions":[{"toStepId":"next"}]},{"id":"next","nodeId":"next"}]
    })).unwrap()).unwrap();
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(1),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let snapshot = publisher
        .run(
            &WorkflowRunner::default(),
            request,
            &context,
            Arc::new(SystemClock),
            &NextDriver,
            CancellationToken::new(),
        )
        .await
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Failed);
    assert_eq!(
        snapshot.failure_kind,
        Some(noko_session::FailureKind::MaxStepsExceeded)
    );
    assert_eq!(host.verify_report(&actor(), &binding, &snapshot), Ok(()));
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn retired_attempt_cannot_publish_a_completed_run() {
    let (root, store) = store();
    let host = host();
    let binding = binding();
    let attempt = host.register(binding.clone()).unwrap();
    let publisher = RuntimeEvidencePublisher::new(attempt, binding.clone(), store.clone());
    host.retire(&binding).unwrap();
    assert!(run(publisher).await.is_err());
    assert!(matches!(
        store.load(&SessionId::new("session").unwrap()),
        Err(noko_session::store::StoreError::NotFound)
    ));
    drop(store);
    std::fs::remove_dir_all(root).unwrap();
}

const SOURCE_TOKEN: &[u8] = b"synthetic-original-credential-32bytes";
fn now() -> InstantUtc {
    "2026-12-01T04:00:00Z".parse().unwrap()
}
fn snapshot(session: &str, status: SessionStatus) -> SessionSnapshot {
    let id = SessionId::new(session).unwrap();
    SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status,
        failure_kind: None,
        current_step_id: None,
        created_at: now(),
        updated_at: now(),
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    }
}
fn suspension_fixture(root: &std::path::Path) -> SqliteStore {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = SqliteStore::from_database(noko_store_sqlite::schema::open(root).unwrap());
    store.immediate_transaction(|tx| {
    let conn = tx.connection();
    work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
    conn
        .execute("INSERT INTO work_intents VALUES('intent','{}')", [])
        .unwrap();
    let mut task = Task::new(
        TaskId::new("task").unwrap(),
        IntentId::new("intent").unwrap(),
        "test".into(),
        "test".into(),
    );
    task.state = TaskState::Running;
    task.fence = 5;
    task.plan = Some(TaskPlan::Workflow {
        workflow: WorkflowReference {
            name: "workflow".into(),
            scope: None,
            workflow_definition_dir: None,
        },
    });
    conn
        .execute(
            "INSERT INTO work_tasks VALUES('task','intent',1,5,'running',?1)",
            params![serde_json::to_string(&task).unwrap()],
        )
        .unwrap();
    let attempt = Attempt {
        id: AttemptId::new("source-attempt").unwrap(),
        task_id: task.id,
        generation: 4,
        session_id: "source-session".into(),
        entry: AttemptEntry::Start,
        lineage: None,
        isolation: None,
        state: AttemptState::Prepared,
        outcome: None,
        launch: Some(AttemptLaunchMetadata {
            phase: LaunchPhase::Authorized,
            token_digest: String::new(),
            reserved_at: now(),
            authorized_at: Some(now()),
            node_started_at: None,
            updated_at: now(),
        }),
        judged_attempt_id: None,
        takeover_lineage: None,
        superseded_by_fence: None,
    };
    conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('source-session','source-attempt','task','prepared',4,'authorized',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
    conn
        .execute(
            "INSERT INTO work_leases VALUES('source-session',5,'active',?1,'2026-12-01T04:10:00Z')",
            params![lease::credential_digest(SOURCE_TOKEN)],
        )
        .unwrap();
    let mut packet = DurablePacket::new(HandoverContract {
        guard_policy: json!({}),
        properties: serde_json::from_value(json!({"resumeStepId":"next"})).unwrap(),
    });
    packet.properties = serde_json::from_value(json!({"id":"handover","taskId":"task","intentId":"intent","fromAttemptId":"source-attempt","fromSessionId":"source-session","generation":4,"createdAt":"2026-12-01T04:00:00.000Z","reason":{"kind":"userPresenceRequired","presence":{"traits":["screen"]}},"workflow":{"workflowId":"workflow"}})).unwrap();
    let packet = packet.sealed().unwrap();
    tx.save_snapshot_tx(&snapshot("source-session", SessionStatus::Running))?;
    let suspended = snapshot("source-session", SessionStatus::Suspended);
    let report = report::ReportInput {
        attempt_id: &attempt.id,
        fence: 5,
        lease_credential: SOURCE_TOKEN,
        snapshot: &suspended,
        deliverables: &[],
        handover: Some(&packet),
        now: now(),
    };
    report::stage_suspension(tx, &report).unwrap();
    Ok(())
    }).unwrap();
    store
}

fn suspension_binding() -> HandoverRuntimeBinding {
    HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: "source-attempt".into(),
        session_id: "source-session".into(),
        fence: 5,
        host_id: "host".into(),
    }
}

#[test]
fn staged_suspension_is_bound_and_survives_reopen() {
    let (root, initial) = store();
    drop(initial);
    drop(suspension_fixture(&root.canonicalize().unwrap()));
    let reopened = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let binding = suspension_binding();
    let snap = snapshot("source-session", SessionStatus::Suspended);
    let clock = FakeClock::new(now());
    for field in 0..5 {
        let host = host();
        let attempt = host.register(binding.clone()).unwrap();
        let mut wrong = binding.clone();
        match field {
            0 => wrong.task_id = "other".into(),
            1 => wrong.attempt_id = "other".into(),
            2 => wrong.session_id = "other".into(),
            3 => wrong.host_id = "other".into(),
            _ => wrong.fence += 1,
        }
        assert!(
            RuntimeEvidencePublisher::new(attempt, wrong, reopened.clone())
                .publish_suspension(&clock)
                .is_err()
        );
        assert_eq!(
            host.verify_report(&actor(), &binding, &snap),
            Err(HandoverErrorCode::Unauthorized)
        );
    }
    let host = host();
    let attempt = host.register(binding.clone()).unwrap();
    RuntimeEvidencePublisher::new(attempt, binding.clone(), reopened.clone())
        .publish_suspension(&clock)
        .unwrap();
    assert_eq!(host.verify_report(&actor(), &binding, &snap), Ok(()));
    let packet = host
        .continuation(&actor(), &binding, &snap)
        .unwrap()
        .unwrap();
    assert_eq!(
        packet
            .properties
            .get("fromAttemptId")
            .and_then(|v| v.as_str()),
        Some("source-attempt")
    );
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn missing_stale_and_retired_candidates_remain_opaque() {
    let (root, initial) = store();
    drop(initial);
    drop(suspension_fixture(&root.canonicalize().unwrap()));
    let reopened = Arc::new(SqliteStore::from_database(
        schema::open(&root.canonicalize().unwrap()).unwrap(),
    ));
    let binding = suspension_binding();
    let snap = snapshot("source-session", SessionStatus::Suspended);
    let registry = host();
    let attempt = registry.register(binding.clone()).unwrap();
    let expired = FakeClock::new("2026-12-01T04:10:00Z".parse().unwrap());
    let stale = RuntimeEvidencePublisher::new(attempt, binding.clone(), reopened.clone())
        .publish_suspension(&expired);
    assert!(matches!(
        stale,
        Err(noko_graphql::handover::RuntimePublisherError::Evidence(
            HandoverErrorCode::Unauthorized
        ))
    ));
    assert_eq!(
        registry.verify_report(&actor(), &binding, &snap),
        Err(HandoverErrorCode::Unauthorized)
    );
    let retired_host = host();
    let attempt = retired_host.register(binding.clone()).unwrap();
    retired_host.retire(&binding).unwrap();
    assert!(
        RuntimeEvidencePublisher::new(attempt, binding.clone(), reopened.clone())
            .publish_suspension(&FakeClock::new(now()))
            .is_err()
    );
    reopened.immediate_transaction(|tx| {
        tx.connection().execute("DELETE FROM work_evidence WHERE id='evidence-suspension-candidate-source-attempt'", []).unwrap();
        Ok(())
    }).unwrap();
    let missing_host = host();
    let attempt = missing_host.register(binding.clone()).unwrap();
    let missing = RuntimeEvidencePublisher::new(attempt, binding.clone(), reopened.clone())
        .publish_suspension(&FakeClock::new(now()));
    assert!(matches!(
        missing,
        Err(noko_graphql::handover::RuntimePublisherError::Evidence(
            HandoverErrorCode::Unauthorized
        ))
    ));
    assert_eq!(
        missing_host.verify_report(&actor(), &binding, &snap),
        Err(HandoverErrorCode::Unauthorized)
    );
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn runner_rejects_a_mismatched_capability_binding() {
    for field in 0..4 {
        let (root, store) = store();
        let host = host();
        let registered = binding();
        let attempt = host.register(registered.clone()).unwrap();
        let mut wrong = registered.clone();
        match field {
            0 => wrong.task_id = "other".into(),
            1 => wrong.attempt_id = "other".into(),
            2 => wrong.host_id = "other".into(),
            _ => wrong.fence += 1,
        }
        assert!(
            run(RuntimeEvidencePublisher::new(attempt, wrong, store.clone()))
                .await
                .is_err()
        );
        assert!(matches!(
            store.load(&SessionId::new("session").unwrap()),
            Err(noko_session::store::StoreError::NotFound)
        ));
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[tokio::test]
async fn graphql_deferred_request_stages_drained_continuation() {
    graphql_request_during_step(false).await;
}

#[tokio::test]
async fn graphql_immediate_request_cancels_running_attempt() {
    graphql_request_during_step(true).await;
}

async fn graphql_request_during_step(immediate: bool) {
    use async_graphql::{EmptySubscription, Request, Schema};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use noko_graphql::handover::{HandoverMutation, HandoverQuery, HostTaskHandoverProvider};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::Notify;

    struct BlockingDriver {
        entered: Notify,
        release: Notify,
        start_count: AtomicUsize,
    }
    impl StepExecutionDriver for BlockingDriver {
        fn execute_and_validate<'a>(
            &'a self,
            step: &'a ValidatedStep,
            _: &'a SessionSnapshot,
            _: &'a ExecutionId,
            _: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Box::pin(async move {
                if step.step.id.as_str() == "start" {
                    self.start_count.fetch_add(1, Ordering::SeqCst);
                    self.entered.notify_one();
                    self.release.notified().await;
                }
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
    let (root, store) = store();
    let root = root.canonicalize().unwrap();
    store.immediate_transaction(|tx| {
        work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
        let conn = tx.connection();
        let mut task = Task::new(TaskId::new("task").unwrap(), IntentId::new("intent").unwrap(), "test".into(), "test".into());
        task.state = TaskState::Running;
        task.fence = 1;
        task.plan = Some(TaskPlan::Workflow { workflow: WorkflowReference { name: "workflow".into(), scope: None, workflow_definition_dir: None } });
        let attempt = Attempt { id: AttemptId::new("attempt").unwrap(), task_id: task.id.clone(), generation: 1, session_id: "session".into(), entry: AttemptEntry::Start, lineage: None, isolation: None, state: AttemptState::Running, outcome: None, launch: Some(AttemptLaunchMetadata { phase: LaunchPhase::NodeStarted, token_digest: String::new(), reserved_at: now(), authorized_at: Some(now()), node_started_at: Some(now()), updated_at: now() }), judged_attempt_id: None, takeover_lineage: None, superseded_by_fence: None };
        conn.execute("INSERT INTO work_intents VALUES('intent','{}')", []).unwrap();
        conn.execute("INSERT INTO work_tasks VALUES('task','intent',1,1,'running',?1)", params![serde_json::to_string(&task).unwrap()]).unwrap();
        conn.execute("INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,payload_json) VALUES('session','attempt','task','running',1,'nodeStarted',?1)", params![serde_json::to_string(&attempt).unwrap()]).unwrap();
        conn.execute("INSERT INTO work_leases VALUES('session',1,'active',?1,'2026-12-01T04:10:00Z')", params![lease::credential_digest(b"01234567890123456789012345678901")]).unwrap();
        conn.execute("INSERT INTO work_evidence VALUES('evidence-placement-attempt','task','session',?1)", params![json!({"kind":"placement","hostId":"host"}).to_string()]).unwrap();
        Ok(())
    }).unwrap();
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"workflow","nodes":[{"id":"start","kind":"agent"},{"id":"next","kind":"agent"}],"steps":[{"id":"start","nodeId":"start","transitions":[{"toStepId":"next"}]},{"id":"next","nodeId":"next"}]})).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let mut initial = snapshot("session", SessionStatus::Created);
    initial.current_step_id = Some(StepId::new("start").unwrap());
    noko_store_sqlite::attempt_proof::create_claimed(
        &store, &initial, "owner", "workflow",
        &json!({"kind":"workStart","taskId":"task","attemptId":"attempt","fence":1,"hostId":"host","sessionId":"session","workflowId":"workflow","attemptGeneration":1,"claimGeneration":"generation","leaseCredentialDigest":lease::credential_digest(b"01234567890123456789012345678901"),"workflowEvidence":{"workflow":definition.authored(),"payloads":payloads}}),
        "generation",
    ).unwrap();
    let runtime_host = Arc::new(host());
    let clock = Arc::new(FakeClock::new(now()));
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        store.clone(),
        runtime_host.clone(),
        clock.clone(),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    let driver = Arc::new(BlockingDriver {
        entered: Notify::new(),
        release: Notify::new(),
        start_count: AtomicUsize::new(0),
    });
    let binding = binding();
    let capability = runtime_host
        .register_direct(binding.clone(), driver.clone())
        .unwrap();
    let publisher =
        RuntimeEvidencePublisher::new_direct(capability, binding.clone(), store.clone());
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = PreflightRequest {
        definition: definition.clone(),
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(2),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let runner = WorkflowRunner::default();
    let running = publisher.run_claimed_suspendable(
        &runner,
        request,
        &context,
        clock.clone(),
        driver.as_ref(),
        CancellationToken::new(),
        zeroize::Zeroizing::new(b"01234567890123456789012345678901".to_vec()),
        "owner",
        "generation",
    );
    let requester = async {
        driver.entered.notified().await;
        let response = schema.execute(Request::new(format!("mutation {{ requestTaskHandover(input:{{taskId:\"task\",reason:\"handover\",immediate:{immediate}}}) {{ requestId errors {{ code }} }} }}")).data(actor())).await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap()["requestTaskHandover"]["errors"],
            json!([])
        );
        driver.release.notify_one();
    };
    let result = {
        tokio::pin!(running);
        tokio::pin!(requester);
        tokio::select! {
            result = &mut running => panic!("runner finished before request: {result:?}"),
            () = &mut requester => running.await.unwrap(),
        }
    };
    if immediate {
        assert_eq!(result.status, SessionStatus::Cancelled);
        assert_eq!(
            runtime_host.continuation(&actor(), &binding, &result),
            Ok(None)
        );
        drop(schema);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
        return;
    }
    assert_eq!(result.status, SessionStatus::Suspended);
    assert_eq!(result.current_step_id.as_ref().unwrap().as_str(), "next");
    assert_eq!(driver.start_count.load(Ordering::SeqCst), 1);
    // Drop every runtime host and database handle before recovering the report.
    drop(schema);
    drop(runtime_host);
    drop(store);
    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    assert_eq!(reopened.load(&result.session_id).unwrap(), result);
    let host = Arc::new(host());
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        reopened.clone(),
        host.clone(),
        clock.clone(),
        NonZeroUsize::new(2).unwrap(),
    ));
    let reopened_schema = Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        EmptySubscription,
    )
    .finish();
    let report = reopened_schema.execute(Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState handoverId errors { code } } }").variables(async_graphql::Variables::from_json(json!({"input":{"attemptId":"attempt","token":URL_SAFE_NO_PAD.encode(b"01234567890123456789012345678901"),"snapshot":result,"deliverables":[]}}))).data(actor())).await;
    assert!(report.errors.is_empty(), "{:?}", report.errors);
    let report = report.data.into_json().unwrap();
    assert_eq!(report["reportAttempt"]["errors"], json!([]));
    assert_eq!(report["reportAttempt"]["taskState"], "waiting");
    let handover_id = report["reportAttempt"]["handoverId"].as_str().unwrap();
    let takeover = reopened_schema.execute(Request::new(format!("mutation {{ takeoverTask(input:{{taskId:\"task\",handoverId:\"{handover_id}\",hostId:\"host\",traits:[]}}) {{ attemptId sessionId fence heartbeatToken packet {{ resumeStepId }} errors {{ code }} }} }}")).data(actor())).await;
    assert!(takeover.errors.is_empty(), "{:?}", takeover.errors);
    let takeover = takeover.data.into_json().unwrap();
    assert_eq!(takeover["takeoverTask"]["errors"], json!([]));
    assert_eq!(takeover["takeoverTask"]["packet"]["resumeStepId"], "next");
    let takeover = &takeover["takeoverTask"];
    let successor = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: takeover["attemptId"].as_str().unwrap().into(),
        session_id: takeover["sessionId"].as_str().unwrap().into(),
        fence: takeover["fence"].as_u64().unwrap(),
        host_id: "host".into(),
    };
    let token = URL_SAFE_NO_PAD
        .decode(takeover["heartbeatToken"].as_str().unwrap())
        .unwrap();
    let capability = host
        .register_direct(successor.clone(), driver.clone())
        .unwrap();
    let publisher = RuntimeEvidencePublisher::new_direct(capability, successor, reopened.clone());
    let request = PreflightRequest {
        definition,
        payloads: &payloads,
        fresh: true,
        resume: false,
        rerun: false,
        max_steps: Some(2),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let resumed = publisher
        .run_suspendable(
            &runner,
            request,
            &context,
            clock.clone(),
            driver.as_ref(),
            CancellationToken::new(),
            zeroize::Zeroizing::new(token),
        )
        .await
        .unwrap();
    assert_eq!(resumed.status, SessionStatus::Completed);
    assert_eq!(resumed.executions.len(), 1);
    assert_eq!(resumed.executions[0].step_id.as_str(), "next");
    assert_eq!(driver.start_count.load(Ordering::SeqCst), 1);
    drop(reopened_schema);
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
