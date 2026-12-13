use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::{
    Scope,
    execution::{
        ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider, SqliteExecutionProvider,
    },
    handover::{
        HandoverPlacement, HandoverPrincipalPolicy, HandoverRuntimeBinding, RuntimeHandoverHost,
    },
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
    work_execution::{ClaimedWorkAttempt, ClaimedWorkExecutor, work_channel},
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

pub(super) struct Fixture;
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
    let mut config = ports(root.clone(), store.clone());
    config.grants.insert(
        (origin, WorkflowId::new("fixture").unwrap()),
        WorkflowGrants::default(),
    );
    let factory = catalog_execution_factory(
        inline,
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
    let (launcher, _ingress) = work_channel(store.clone(), NonZeroUsize::new(1).unwrap());
    let task = TaskId::new("task").unwrap();
    let attempt = AttemptId::new("attempt").unwrap();
    let decision = DecisionId::new("decision").unwrap();
    let _result = launcher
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
    let executor = ClaimedWorkExecutor {
        factory,
        host,
        store: store.clone(),
        clock,
    };
    let make_attempt = |fence| ClaimedWorkAttempt {
        workflow_name: "fixture".into(),
        binding: HandoverRuntimeBinding {
            task_id: "task".into(),
            attempt_id: "attempt".into(),
            session_id: "session".into(),
            fence,
            host_id: "host".into(),
        },
        owner: "owner".into(),
        generation: "generation".into(),
        credential: zeroize::Zeroizing::new(vec![2; 32]),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(10),
        executor.run(make_attempt(1), CancellationToken::new()),
    )
    .await
    .unwrap()
    .unwrap();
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
    let reason: String = store.transaction(|tx| Ok(tx.connection().query_row("SELECT json(json_extract(payload_json,'$.packet.reason')) FROM work_evidence WHERE id='evidence-suspension-candidate-attempt'", [], |row| row.get(0)).unwrap())).unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&reason).unwrap(),
        json!({"kind":"userInputRequired", "question":{"id":"approval", "text":"Approve?", "answerSchema":{"type":"object"}}})
    );
}
