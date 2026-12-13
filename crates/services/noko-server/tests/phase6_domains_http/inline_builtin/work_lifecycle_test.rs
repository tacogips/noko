#![forbid(unsafe_code)]

use super::*;
use noko_sqlitex::turso::params;

use std::{future::Future, num::NonZeroUsize, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc};

use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::{
    handover::{
        HandoverHost, HandoverPlacement, HandoverPrincipalPolicy, HandoverRuntimeBinding,
        RuntimeEvidencePublisher, RuntimeHandoverHost,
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
use noko_sandbox::{ContainerInventory, DefaultContainerOverrides};
use noko_server::builtin_execution::{NativeServerConfig, serve_catalog_with_work};
use noko_server::work_execution::{HumanFullRerunAuthority, work_channel_with_human_authority};
use noko_session::{
    ClaimedSessionStore, ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore,
    StepExecution,
};
use noko_store_sqlite::{SqliteStore, schema};
use noko_work::{
    enums::TaskState,
    ids::{AttemptId, DecisionId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    placement::resolver::{Host, Requirement},
    task::Task,
    workstore::{schema as work_schema, start::StartInput},
};
use noko_workflow::model::WorkflowId;
use noko_workflow::{
    model::{StepId, WorkflowDefinition},
    validate::{PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use tokio_util::sync::CancellationToken;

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
#[tokio::test]
async fn production_composed_work_handover() {
    graphql_request_during_step(false, false).await;
}

fn now() -> InstantUtc {
    "2026-12-01T04:00:00Z".parse().unwrap()
}

#[tokio::test]
async fn human_repeat_uses_catalog_serving() {
    graphql_request_during_step(false, true).await;
}

async fn graphql_request_during_step(immediate: bool, repeat: bool) {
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
    for dir in [
        "temporary",
        "temporary-workflows/.registry-state/locks",
        "temporary-workflows/.registry-state/transactions",
        "workflows/workflow",
    ] {
        std::fs::create_dir_all(root.join(dir)).unwrap();
        std::fs::set_permissions(root.join(dir), std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let workflow_json = json!({"id":"workflow","nodes":[{"id":"start","kind":"agent"},{"id":"next","kind":"agent"}],"steps":[{"id":"start","nodeId":"start","transitions":[{"toStepId":"next"}]},{"id":"next","nodeId":"next"}]});
    std::fs::write(
        root.join("workflows/workflow/workflow.json"),
        serde_json::to_vec(&workflow_json).unwrap(),
    )
    .unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let query = noko_registry::catalog::WorkflowQuery {
        scope: noko_registry::catalog::WorkflowScope::User,
        name: "workflow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    let origin = catalog.resolve(&query).unwrap().candidate.origin_id;
    let (_, bundle) = catalog.load_resolved(&query).unwrap();
    let definition = WorkflowDefinition::materialize(bundle.workflow).unwrap();
    let payloads = bundle.node_payloads;
    let workflow_evidence = json!({"workflow": definition.authored(), "payloads": payloads});
    let id = SessionId::new("session").unwrap();
    let initial = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("workflow").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("start").unwrap()),
        created_at: now(),
        updated_at: now(),
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let placement = Host {
        host_id: "host".into(),
        observed_at_ms: now().timestamp_millis(),
        capacity: Some(1),
        traits: Default::default(),
        plugins: Default::default(),
        backends: Default::default(),
    };
    let requirements = [Requirement {
        id: "workflow".into(),
        required_traits: Default::default(),
        plugin: None,
        backend: None,
    }];
    store
        .immediate_transaction(|tx| {
            work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
            let conn = tx.connection();
            let mut task = Task::new(
                TaskId::new("task").unwrap(),
                IntentId::new("intent").unwrap(),
                "test".into(),
                "test".into(),
            );
            task.state = TaskState::Ready;
            task.completion.requires_human_accept = repeat;
            task.plan = Some(TaskPlan::Workflow {
                workflow: WorkflowReference {
                    name: "workflow".into(),
                    scope: None,
                    workflow_definition_dir: None,
                },
            });
            conn.execute("INSERT INTO work_intents VALUES('intent','{}')", [])
                .unwrap();
            conn.execute(
                "INSERT INTO work_tasks VALUES('task','intent',1,0,'ready',?1)",
                params![serde_json::to_string(&task).unwrap()],
            )
            .unwrap();
            Ok(())
        })
        .unwrap();
    struct HumanAuthority;
    impl HumanFullRerunAuthority for HumanAuthority {
        fn permits(&self, owner: &str, _: &noko_work::records::Decision) -> bool {
            owner == "owner"
        }
    }
    let (launcher, ingress) = work_channel_with_human_authority(
        store.clone(),
        NonZeroUsize::new(1).unwrap(),
        Some(Arc::new(HumanAuthority)),
    );
    let task_id = TaskId::new("task").unwrap();
    let attempt_id = AttemptId::new("attempt").unwrap();
    let decision_id = DecisionId::new("decision").unwrap();
    let first = launcher
        .start(StartInput {
            task_id: &task_id,
            expected_version: 1,
            attempt_id: &attempt_id,
            decision_id: &decision_id,
            snapshot: &initial,
            workflow_evidence: &workflow_evidence,
            owner: "owner",
            local_host: &placement,
            workers: &[],
            requirements: &requirements,
            placement_maximum_age_ms: 300_000,
            claim_generation: "generation",
            launch_token: &[1; 32],
            lease_credential: b"01234567890123456789012345678901",
            now: now(),
        })
        .unwrap();
    let stale_claim = noko_store_sqlite::attempt_proof::ClaimedStore::bind(
        &store,
        &initial,
        "owner",
        "generation",
    )
    .unwrap();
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
    struct Projector;
    impl noko_session::AttachmentProjector for Projector {
        fn project(
            &self,
            _: &noko_session::Attachment,
        ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError> {
            unreachable!()
        }
    }
    impl noko_runner::runner::dispatch::MonitoredOutput for BlockingDriver {
        fn validate_and_stage(
            &self,
            _: &ValidatedStep,
            value: serde_json::Value,
        ) -> Result<StagedStepOutput, String> {
            Ok(StagedStepOutput {
                accepted_output: value,
                pending_route_publication: json!({}),
            })
        }
        fn publish(
            &self,
            step: &ValidatedStep,
            snapshot: &SessionSnapshot,
            execution: &StepExecution,
        ) -> Result<Option<StepId>, String> {
            StepExecutionDriver::publish(self, step, snapshot, execution)
        }
    }
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [(
            "workflow".into(),
            (origin, WorkflowId::new("workflow").unwrap()),
        )]
        .into_iter()
        .collect(),
        plugins: PluginCatalog::default(),
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: driver.clone(),
            monitored_factory: None,
            output: driver.clone(),
            projector: Arc::new(Projector),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let domains = Arc::new(full_profiles::Domains::default());
    let providers = GraphqlProviderBundle {
        registry: Arc::new(Registry::default()),
        plugins: Arc::new(GraphPlugin::default()),
        routines: Arc::new(RoutineProvider::new(
            store.clone(),
            root.join("events"),
            root.to_str().unwrap().to_owned(),
            None,
            None,
        )),
        definition: Arc::new(DefinitionProvider::new(
            store.clone(),
            Arc::new(Authority(Mutex::new(vec![]))),
        )),
        handover: Arc::new(Provider::default()),
        execution: Arc::new(noko_graphql::execution::SqliteExecutionProvider::new(
            store.clone(),
            factory.clone(),
            clock.clone(),
        )),
        console: Arc::new(Console),
        configuration: Arc::new(Config),
        providers: domains,
    };
    let builtins = BuiltinPorts {
        root: root.clone(),
        grants: BTreeMap::new(),
        command: None,
        data_config: Arc::new(Ports),
        store: store.clone(),
        clock: clock.clone(),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new({
            let root = root.clone();
            move || PluginLaunchHost {
                app_root: root.clone(),
                owner_home: root.clone(),
                worker_executable: root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            }
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Ports),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(1),
    };
    let ports = noko_server::builtin_execution::CatalogServerPorts {
        profile: HostSurfaceProfile::ServeBrowser,
        providers,
        factory,
        native: NativeServerConfig {
            #[cfg(target_os = "linux")]
            linux_brokers: BTreeMap::new(),
            nodes: BTreeMap::new(),
            inventory: ContainerInventory::default(),
            default_container: DefaultContainerOverrides::default(),
        },
        builtins,
        restricted_machine: false,
        admission: ServerAdmission {
            authority: "localhost".into(),
            origin: "http://localhost".into(),
            csrf_token: b"csrf".to_vec(),
            anonymous_scope: Some(Scope::Read),
        },
        principals: Arc::new(Sources),
        identity: ServerIdentity::new(uuid::Uuid::new_v4(), "Fixture").unwrap(),
    };
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let shutdown = CancellationToken::new();
    let work = tokio::spawn(serve_catalog_with_work(
        listener,
        ports,
        ConnectionLimits::default(),
        shutdown.clone(),
        ingress,
        runtime_host.clone(),
    ));
    let (_, health) = post(
        address,
        "Authorization: Bearer operate\r\n",
        "{ __typename }",
    )
    .await;
    assert!(health.get("errors").is_none(), "{health}");
    if repeat {
        driver.entered.notified().await;
        driver.release.notify_one();
        let failed = first.await.unwrap().unwrap();
        assert_eq!(failed.status, SessionStatus::Completed);
        let report = schema.execute(Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState errors { code } } }")
            .variables(async_graphql::Variables::from_json(json!({"input":{"attemptId":"attempt","token":URL_SAFE_NO_PAD.encode(b"01234567890123456789012345678901"),"snapshot":failed,"deliverables":[]}}))).data(actor())).await;
        assert!(report.errors.is_empty(), "{:?}", report.errors);
        let report = report.data.into_json().unwrap();
        assert_eq!(report["reportAttempt"]["errors"], json!([]));
        assert_eq!(report["reportAttempt"]["taskState"], "needsDecision");
        let version: i64 = store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row("SELECT version FROM work_tasks WHERE id='task'", [], |r| {
                        r.get(0)
                    })
                    .unwrap())
            })
            .unwrap();
        let version = u64::try_from(version).unwrap();
        let repeat_id = DecisionId::new("human-decision").unwrap();
        let next_attempt = AttemptId::new("repeat-attempt").unwrap();
        let mut next = initial.clone();
        next.session_id = SessionId::new("repeat-session").unwrap();
        next.root_session_id = next.session_id.clone();
        let decision = noko_work::records::Decision {
            id: repeat_id.clone(),
            task_id: task_id.clone(),
            attempt_id: Some(attempt_id.clone()),
            producer: noko_work::records::DecisionProducer::Human,
            kind: noko_work::records::DecisionKind::Rerun { from_step_id: None },
            reason: "retry".into(),
            caused_by: vec![],
            created_at: now(),
        };
        let input = |owner, expected_version| StartInput {
            task_id: &task_id,
            expected_version,
            attempt_id: &next_attempt,
            decision_id: &repeat_id,
            snapshot: &next,
            workflow_evidence: &workflow_evidence,
            owner,
            local_host: &placement,
            workers: &[],
            requirements: &requirements,
            placement_maximum_age_ms: 300_000,
            claim_generation: "repeat-generation",
            launch_token: &[3; 32],
            lease_credential: &[4; 32],
            now: now(),
        };
        assert!(
            launcher
                .human_full_rerun(input("other", version), &decision)
                .is_err()
        );
        assert!(
            launcher
                .human_full_rerun(input("owner", version - 1), &decision)
                .is_err()
        );
        let mut machine = decision.clone();
        machine.producer = noko_work::records::DecisionProducer::AgentDirector;
        assert!(
            launcher
                .human_full_rerun(input("owner", version), &machine)
                .is_err()
        );
        let mut wrong_predecessor = decision.clone();
        wrong_predecessor.attempt_id = Some(AttemptId::new("other-attempt").unwrap());
        assert!(
            launcher
                .human_full_rerun(input("owner", version), &wrong_predecessor)
                .is_err()
        );
        let changed_evidence = json!({"workflow":{"id":"workflow"},"payloads":{"other":{}}});
        let mut changed = input("owner", version);
        changed.workflow_evidence = &changed_evidence;
        assert!(launcher.human_full_rerun(changed, &decision).is_err());
        let saved_task: String = store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row(
                        "SELECT payload_json FROM work_tasks WHERE id='task'",
                        [],
                        |r| r.get(0),
                    )
                    .unwrap())
            })
            .unwrap();
        store.immediate_transaction(|tx| { tx.connection().execute("UPDATE work_tasks SET payload_json=json_set(payload_json, '$.guard.budget', json('{\"maxAttempts\":1}')) WHERE id='task'", []).unwrap(); Ok(()) }).unwrap();
        assert!(
            launcher
                .human_full_rerun(input("owner", version), &decision)
                .is_err()
        );
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute(
                        "UPDATE work_tasks SET payload_json=?1 WHERE id='task'",
                        params![&saved_task],
                    )
                    .unwrap();
                Ok(())
            })
            .unwrap();
        let untouched: (i64, i64) = store.transaction(|tx| Ok(tx.connection().query_row("SELECT version, (SELECT count(*) FROM work_decisions WHERE id='human-decision') FROM work_tasks WHERE id='task'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap())).unwrap();
        assert_eq!(untouched, (version as i64, 0));
        let second = launcher
            .human_full_rerun(input("owner", version), &decision)
            .unwrap();
        let mut second = second;
        tokio::select! {
            () = driver.entered.notified() => {},
            outcome = &mut second => panic!("repeat ended before dispatch: {outcome:?}"),
            () = tokio::time::sleep(std::time::Duration::from_secs(5)) => panic!("repeat dispatch timed out"),
        }
        driver.release.notify_one();
        let completed = second.await.unwrap().unwrap();
        assert_eq!(completed.status, SessionStatus::Completed);
        let provenance: (i64, String) = store.transaction(|tx| Ok(tx.connection().query_row(
            "SELECT generation, json_extract(payload_json, '$.entry.kind') FROM work_attempts WHERE attempt_id='repeat-attempt'", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap())).unwrap();
        assert_eq!(provenance, (2, "rerunFromStep".into()));
        shutdown.cancel();
        work.await.unwrap().unwrap();
        drop(schema);
        drop(launcher);
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
        return;
    }
    let catalog = PluginCatalog::default();
    let context = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let runner = WorkflowRunner::default();
    let running = async { first.await.unwrap() };
    let requester = async {
        driver.entered.notified().await;
        let response = schema.execute(Request::new(format!("mutation {{ requestTaskHandover(input:{{taskId:\"task\",reason:\"handover\",immediate:{immediate}}}) {{ requestId errors {{ code }} }} }}")).data(actor())).await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        assert_eq!(
            response.data.into_json().unwrap()["requestTaskHandover"]["errors"],
            json!([])
        );
        shutdown.cancel();
        tokio::task::yield_now().await;
        assert!(!work.is_finished(), "shutdown must join active work");
        driver.release.notify_one();
    };
    tokio::pin!(running);
    let result = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        tokio::select! {
            result = &mut running => panic!("runner ended before request: {result:?}"),
            () = requester => running.await,
        }
    })
    .await
    .expect("handover flow timed out")
    .unwrap();
    work.await.unwrap().unwrap();
    drop(launcher);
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
    assert!(stale_claim.save_claimed(&result, &result).is_err());
    drop(stale_claim);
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
    reopened.immediate_transaction(|tx| {
        tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=CAST(json_set(admission_json, '$.hostId', 'other') AS BLOB) WHERE session_id='session'", []).unwrap();
        Ok(())
    }).unwrap();
    let denied = reopened_schema.execute(Request::new(format!("mutation {{ takeoverTask(input:{{taskId:\"task\",handoverId:\"{handover_id}\",hostId:\"host\",traits:[]}}) {{ attemptId sessionId fence heartbeatToken packet {{ resumeStepId }} errors {{ code }} }} }}")).data(actor())).await;
    assert_eq!(
        denied.data.into_json().unwrap()["takeoverTask"]["errors"][0]["code"],
        "conflict"
    );
    reopened.immediate_transaction(|tx| {
        tx.connection().execute("UPDATE workflow_execution_admissions SET admission_json=CAST(json_set(admission_json, '$.hostId', 'host') AS BLOB) WHERE session_id='session'", []).unwrap();
        Ok(())
    }).unwrap();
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
        .run_claimed_suspendable(
            &runner,
            request,
            &context,
            clock.clone(),
            driver.as_ref(),
            CancellationToken::new(),
            zeroize::Zeroizing::new(token),
            "owner",
            "successor-generation",
        )
        .await
        .unwrap();
    assert_eq!(resumed.status, SessionStatus::Completed);
    let successor_claim: (String, String) = reopened
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT generation, phase FROM workflow_session_claims WHERE session_id=?1",
                    params![resumed.session_id.as_str()],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(
        successor_claim,
        ("successor-generation".into(), "released".into())
    );
    assert_eq!(resumed.executions.len(), 1);
    assert_eq!(resumed.executions[0].step_id.as_str(), "next");
    assert_eq!(driver.start_count.load(Ordering::SeqCst), 1);
    drop(reopened_schema);
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
