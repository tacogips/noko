#![forbid(unsafe_code)]

use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider, SqliteExecutionProvider,
    },
    handover::{
        HandoverMutation, HandoverPlacement, HandoverPrincipalPolicy, HandoverQuery,
        HandoverRuntimeBinding, HostTaskHandoverProvider, RuntimeHandoverHost,
    },
    registry::RegistryPrincipal,
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::{dispatch::MonitoredOutput, execution::StagedStepOutput};
use noko_server::{
    builtin_execution::{
        InlineCatalogFactory, InlineDispatchPorts, ServerNativeHost, catalog_execution_factory,
    },
    work_execution::{ClaimedWorkAttempt, WorkIngress, work_channel_for_host},
};
use noko_session::{
    Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_sqlitex::turso::params;
use noko_work::{
    enums::TaskState,
    ids::{AttemptId, DecisionId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    placement::resolver::{Host, Requirement},
    task::Task,
    workstore::{schema as work_schema, start::StartInput},
};
use noko_workflow::{
    model::{NodeId, PluginId, StepId},
    validate::{PluginCatalog, ValidatedStep},
};
use std::{num::NonZeroUsize, os::unix::fs::PermissionsExt};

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
        step: &ValidatedStep,
        _: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<Option<StepId>, String> {
        Ok((step.step.id.as_str() == "s").then(|| StepId::new("next").unwrap()))
    }
}
impl noko_runner::runner::execution::StepExecutionDriver for Fixture {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a noko_session::ExecutionId,
        _: CancellationToken,
    ) -> Pin<
        Box<
            dyn Future<
                    Output = Result<StagedStepOutput, noko_runner::runner::execution::StepFailure>,
                > + Send
                + 'a,
        >,
    > {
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
        unreachable!()
    }
}

#[tokio::test]
async fn catalog_handover_runs_only_with_admitted_work_authority() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("workflow.json"), serde_json::to_vec(&json!({
        "id":"fixture", "nodes":[{"id":"n", "kind":"plugin", "pluginId":"noko/handover-request", "version":"1", "config":{"reason":"userInputRequired","question":{"id":"approval","text":"Approve?","answerSchema":{"type":"object"}},"resumeStepId":"next"}},{"id":"next", "kind":"agent"}],
        "steps":[{"id":"s", "nodeId":"n", "transitions":[{"toStepId":"next"}]},{"id":"next", "nodeId":"next"}]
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
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let now: InstantUtc = "2026-12-01T04:00:00Z".parse().unwrap();
    let clock = Arc::new(FakeClock::new(now));
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [(
            "fixture".into(),
            (origin.clone(), WorkflowId::new("fixture").unwrap()),
        )]
        .into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/handover-request").unwrap()].into(),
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
            inputs: [(
                (
                    origin.clone(),
                    WorkflowId::new("fixture").unwrap(),
                    NodeId::new("n").unwrap(),
                ),
                json!({"stepId":"forged"}),
            )]
            .into(),
        },
    });
    let mut config = test_ports(root.clone(), store.clone());
    config.grants.insert(
        (origin.clone(), WorkflowId::new("fixture").unwrap()),
        WorkflowGrants::default(),
    );
    let factory = catalog_execution_factory(
        inline.clone(),
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        config,
    )
    .unwrap();
    let provider = SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone());
    let principal = ExecutionPrincipal::for_test("ordinary", Scope::Operate, true);
    let ordinary = provider
        .execute_workflow(
            &principal,
            ExecuteWorkflowInput {
                topic: None,
                workflow_name: "fixture".into(),
                runtime_variables: None,
                instance_identity: None,
                node_patch: None,
                max_steps: Some(1),
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            },
        )
        .await;
    assert!(
        ordinary.is_err(),
        "ordinary execution must not acquire Work authority"
    );
    let trusted = factory.resolve("fixture", None).unwrap();
    let evidence = json!({"workflow":trusted.definition.authored(), "payloads":trusted.payloads});
    let id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("fixture").unwrap(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("s").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    store
        .immediate_transaction(|tx| {
            work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
            let mut task = Task::new(
                TaskId::new("task").unwrap(),
                IntentId::new("intent").unwrap(),
                "test".into(),
                "test".into(),
            );
            task.state = TaskState::Ready;
            task.plan = Some(TaskPlan::Workflow {
                workflow: WorkflowReference {
                    name: "fixture".into(),
                    scope: None,
                    workflow_definition_dir: None,
                },
            });
            tx.connection()
                .execute("INSERT INTO work_intents VALUES('intent','{}')", [])
                .unwrap();
            tx.connection()
                .execute(
                    "INSERT INTO work_tasks VALUES('task','intent',1,0,'ready',?1)",
                    params![serde_json::to_string(&task).unwrap()],
                )
                .unwrap();
            Ok(())
        })
        .unwrap();
    let placement = Host {
        host_id: "host".into(),
        observed_at_ms: now.timestamp_millis(),
        capacity: Some(1),
        traits: Default::default(),
        plugins: Default::default(),
        backends: Default::default(),
    };
    let requirements = [Requirement {
        id: "fixture".into(),
        required_traits: Default::default(),
        plugin: None,
        backend: None,
    }];
    let (launcher, ingress) =
        work_channel_for_host(store.clone(), NonZeroUsize::new(1).unwrap(), "host".into());
    let task = TaskId::new("task").unwrap();
    let attempt = AttemptId::new("attempt").unwrap();
    let decision = DecisionId::new("decision").unwrap();
    let result = launcher
        .start(StartInput {
            task_id: &task,
            expected_version: 1,
            attempt_id: &attempt,
            decision_id: &decision,
            snapshot: &snapshot,
            workflow_evidence: &evidence,
            owner: "owner",
            local_host: &placement,
            workers: &[],
            requirements: &requirements,
            placement_maximum_age_ms: 300_000,
            claim_generation: "generation",
            launch_token: &[1; 32],
            lease_credential: &[2; 32],
            now,
        })
        .unwrap();
    let host = Arc::new(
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
        .unwrap(),
    );
    let shutdown = CancellationToken::new();
    let serving = serve_work(
        root.clone(),
        store.clone(),
        clock.clone(),
        inline.clone(),
        ingress,
        host,
        shutdown.clone(),
    )
    .await;
    let outcome = tokio::time::timeout(Duration::from_secs(10), result)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    shutdown.cancel();
    serving.await.unwrap().unwrap();
    let request: (String, String, String) = store.transaction(|tx| Ok(tx.connection().query_row("SELECT json_extract(payload_json,'$.taskId'), json_extract(payload_json,'$.attemptId'), json_extract(payload_json,'$.authoredEnvelope.reason') FROM work_handover_requests", [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).unwrap())).unwrap();
    assert_eq!(
        request,
        ("task".into(), "attempt".into(), "userInputRequired".into())
    );
    assert_eq!(outcome.status, SessionStatus::Suspended);
    assert_eq!(
        outcome.executions[0].accepted_output.as_ref().unwrap()["stepId"],
        "s"
    );
    let reason: String = store.transaction(|tx| Ok(tx.connection().query_row(
        "SELECT json(json_extract(payload_json,'$.packet.reason')) FROM work_evidence WHERE id='evidence-suspension-candidate-attempt'", [], |row| row.get(0)).unwrap())).unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&reason).unwrap(),
        json!({"kind":"userInputRequired", "question":{"id":"approval", "text":"Approve?", "answerSchema":{"type":"object"}}})
    );
    drop(launcher);
    drop(provider);
    drop(factory);
    drop(store);

    let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let host = Arc::new(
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
        .unwrap(),
    );
    let provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        reopened.clone(),
        host.clone(),
        clock.clone(),
        NonZeroUsize::new(2).unwrap(),
    ));
    let schema = async_graphql::Schema::build(
        HandoverQuery(provider.clone()),
        HandoverMutation(provider),
        async_graphql::EmptySubscription,
    )
    .finish();
    let actor = RegistryPrincipal {
        id: "actor".into(),
        locally_trusted: false,
        authoring: false,
    };
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    let report = schema.execute(async_graphql::Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState handoverId errors { code } } }")
        .variables(async_graphql::Variables::from_json(json!({"input":{"attemptId":"attempt","token":URL_SAFE_NO_PAD.encode([2;32]),"snapshot":outcome,"deliverables":[]}}))).data(actor.clone())).await;
    assert!(report.errors.is_empty(), "{:?}", report.errors);
    let report = report.data.into_json().unwrap();
    assert_eq!(report["reportAttempt"]["errors"], json!([]));
    let handover = report["reportAttempt"]["handoverId"].as_str().unwrap();
    let answer = schema.execute(async_graphql::Request::new("mutation { answerTask(input:{taskId:\"task\",questionId:\"approval\",answer:{}}) { errors { code } } }").data(actor.clone())).await;
    assert!(answer.errors.is_empty(), "{:?}", answer.errors);
    assert_eq!(
        answer.data.into_json().unwrap()["answerTask"]["errors"],
        json!([])
    );
    let mutation = format!(
        "mutation {{ takeoverTask(input:{{taskId:\"task\",handoverId:\"{handover}\",hostId:\"host\",traits:[]}}) {{ attemptId sessionId fence heartbeatToken packet {{ resumeStepId }} errors {{ code }} }} }}"
    );
    let takeover = schema
        .execute(async_graphql::Request::new(&mutation).data(actor.clone()))
        .await;
    assert!(takeover.errors.is_empty(), "{:?}", takeover.errors);
    let takeover = takeover.data.into_json().unwrap();
    assert_eq!(takeover["takeoverTask"]["errors"], json!([]));
    assert_eq!(takeover["takeoverTask"]["packet"]["resumeStepId"], "next");
    let duplicate = schema
        .execute(async_graphql::Request::new(&mutation).data(actor))
        .await
        .data
        .into_json()
        .unwrap();
    assert_ne!(duplicate["takeoverTask"]["errors"], json!([]));
    let takeover = &takeover["takeoverTask"];
    let binding = HandoverRuntimeBinding {
        task_id: "task".into(),
        attempt_id: takeover["attemptId"].as_str().unwrap().into(),
        session_id: takeover["sessionId"].as_str().unwrap().into(),
        fence: takeover["fence"].as_u64().unwrap(),
        host_id: "host".into(),
    };
    let token = URL_SAFE_NO_PAD
        .decode(takeover["heartbeatToken"].as_str().unwrap())
        .unwrap();
    let make_attempt = |binding| ClaimedWorkAttempt {
        workflow_name: "fixture".into(),
        binding,
        owner: "owner".into(),
        generation: "successor-generation".into(),
        credential: zeroize::Zeroizing::new(token.clone()),
    };
    let (launcher, ingress) = work_channel_for_host(
        reopened.clone(),
        NonZeroUsize::new(2).unwrap(),
        "host".into(),
    );
    let mut wrong_host = binding.clone();
    wrong_host.host_id = "other".into();
    assert!(launcher.takeover(make_attempt(wrong_host), now).is_err());
    let abandoned = launcher
        .takeover(make_attempt(binding.clone()), now)
        .unwrap();
    assert!(
        launcher
            .takeover(make_attempt(binding.clone()), now)
            .is_err()
    );
    drop(ingress);
    assert!(abandoned.await.is_err());
    drop(launcher);
    let (launcher, ingress) = work_channel_for_host(
        reopened.clone(),
        NonZeroUsize::new(2).unwrap(),
        "host".into(),
    );
    let result = launcher
        .takeover(make_attempt(binding.clone()), now)
        .unwrap();
    assert!(
        launcher
            .takeover(make_attempt(binding.clone()), now)
            .is_err()
    );
    let (other_launcher, other_ingress) = work_channel_for_host(
        reopened.clone(),
        NonZeroUsize::new(2).unwrap(),
        "host".into(),
    );
    let other_result = other_launcher
        .takeover(make_attempt(binding.clone()), now)
        .unwrap();
    let other_host = Arc::new(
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
        .unwrap(),
    );
    let shutdown = CancellationToken::new();
    let serving = serve_work(
        root.clone(),
        reopened.clone(),
        clock.clone(),
        inline.clone(),
        ingress,
        host,
        shutdown.clone(),
    )
    .await;
    let other_serving = serve_work(
        root.clone(),
        reopened.clone(),
        clock.clone(),
        inline,
        other_ingress,
        other_host,
        shutdown.clone(),
    )
    .await;
    let (first, second) = tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(result, other_result)
    })
    .await
    .unwrap();
    let first = first.unwrap();
    let second = second.unwrap();
    assert_ne!(
        first.is_ok(),
        second.is_ok(),
        "exactly one ingress must execute the successor"
    );
    let resumed = first.or(second).unwrap();
    assert!(launcher.takeover(make_attempt(binding), now).is_err());
    assert_eq!(resumed.status, SessionStatus::Completed);
    assert_eq!(resumed.executions.len(), 1);
    assert_eq!(resumed.executions[0].step_id.as_str(), "next");
    let count: i64 = reopened
        .transaction(|tx| {
            Ok(tx
                .connection()
                .query_row("SELECT count(*) FROM work_handover_requests", [], |r| {
                    r.get(0)
                })
                .unwrap())
        })
        .unwrap();
    assert_eq!(count, 1);
    shutdown.cancel();
    serving.await.unwrap().unwrap();
    other_serving.await.unwrap().unwrap();
}

fn test_ports(
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
) -> BuiltinPorts<NoNetwork, NoBrowser> {
    let launch_root = root.clone();
    BuiltinPorts {
        root,
        grants: BTreeMap::new(),
        command: None,
        data_config: Arc::new(Ports),
        store,
        clock: Arc::new(SystemClock),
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
        launch: Arc::new(move || PluginLaunchHost {
            app_root: launch_root.clone(),
            owner_home: launch_root.clone(),
            worker_executable: launch_root.join("unused"),
            api_url: None,
            build_runtime_parent: None,
            build_tools: BTreeMap::new(),
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Ports),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(1),
    }
}

async fn serve_work(
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    clock: Arc<FakeClock>,
    factory: Arc<InlineCatalogFactory>,
    ingress: WorkIngress,
    host: Arc<RuntimeHandoverHost>,
    shutdown: CancellationToken,
) -> tokio::task::JoinHandle<Result<(), noko_server::builtin_execution::CatalogServeError>> {
    use noko_sandbox::{ContainerInventory, DefaultContainerOverrides};
    use noko_server::builtin_execution::{
        CatalogServerPorts, NativeServerConfig, serve_catalog_with_work,
    };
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
    let mut builtins = test_ports(root, store);
    builtins.clock = clock;
    let origin = factory.selectors.get("fixture").unwrap().0.clone();
    builtins.grants.insert(
        (origin, WorkflowId::new("fixture").unwrap()),
        WorkflowGrants::default(),
    );
    let ports = CatalogServerPorts {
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
    tokio::spawn(serve_catalog_with_work(
        listener,
        ports,
        ConnectionLimits::default(),
        shutdown,
        ingress,
        host,
    ))
}
