//! Claimed Work runs that call another catalog workflow.
use super::handover::Fixture;
use super::*;
use noko_clock::{FakeClock, InstantUtc};
use noko_graphql::execution::ExecutionFactory;
use noko_graphql::handover::{
    HandoverPlacement, HandoverPrincipalPolicy, HandoverRuntimeBinding, RuntimeHandoverHost,
};
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    mutable::MutableRegistry,
};
use noko_runner::runner::{
    dispatch::MonitoredOutput,
    execution::{StagedStepOutput, StepExecutionDriver, StepFailure},
};
use noko_server::{
    builtin_execution::{
        InlineCatalogFactory, InlineDispatchPorts, ServerNativeHost, catalog_execution_factory,
    },
    work_execution::{
        ClaimedWorkAttempt, ClaimedWorkExecutor, WorkAdmissionError, WorkExecutionError,
        with_catalog_callees, work_channel_with_human_authority,
    },
};
use noko_session::{SessionId, SessionSnapshot, SessionStatus, SessionStore, StepExecution};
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
    model::{PluginId, StepId},
    validate::{PluginCatalog, ValidatedStep},
};
use std::{num::NonZeroUsize, os::unix::fs::PermissionsExt};

#[path = "callee_takeover.rs"]
mod takeover;

/// Agent nodes report their own step through the bound publication.
struct Agents;
impl StepExecutionDriver for Agents {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a noko_session::ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!("claimed calls publish through local routes")
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a noko_session::ExecutionId,
        _: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            output.validate_in_session(step, snapshot, json!({"from": step.step.id.as_str()}))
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

struct Run {
    store: Arc<SqliteStore>,
    factory: Arc<dyn ExecutionFactory>,
    clock: Arc<FakeClock>,
    outcome: Result<SessionSnapshot, WorkExecutionError>,
    temp: tempfile::TempDir,
}

/// A Work start of `parent`, which calls `child`, as the launcher answered it.
struct Admitted {
    store: Arc<SqliteStore>,
    factory: Arc<dyn ExecutionFactory>,
    clock: Arc<FakeClock>,
    started: Result<(), WorkAdmissionError>,
    temp: tempfile::TempDir,
}

/// Offer one Work attempt of `parent` to the launcher. `bound` gives the
/// launcher the executing catalog, as a serving host does.
fn admit(child: Value, grand: Option<Value>, unauthorized: &[&str], bound: bool) -> Admitted {
    offer(child, grand, unauthorized, bound, false)
}

/// [`admit`], offered as a start or as an authorized human full rerun.
fn offer(
    child: Value,
    grand: Option<Value>,
    unauthorized: &[&str],
    bound: bool,
    human_rerun: bool,
) -> Admitted {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let parent = json!({"id":"parent",
        "nodes":[{"id":"a","kind":"agent"}],
        "steps":[
            {"id":"s","nodeId":"a","transitions":[{"toWorkflowId":"child","toStepId":"c","resumeStepId":"next"}]},
            {"id":"next","nodeId":"a"}]});
    let mut workflows = vec![("parent", &parent), ("child", &child)];
    workflows.extend(grand.as_ref().map(|grand| ("grand", grand)));
    for &(name, body) in &workflows {
        let dir = root.join("workflows").join(name);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("workflow.json"), serde_json::to_vec(body).unwrap()).unwrap();
    }
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    for directory in ["locks", "transactions"] {
        std::fs::create_dir_all(
            root.join("temporary-workflows/.registry-state")
                .join(directory),
        )
        .unwrap();
    }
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
    let origin = |name: &str| {
        catalog
            .resolve(&WorkflowQuery {
                scope: WorkflowScope::User,
                name: name.into(),
                origin_id: None,
                include_deactivated: false,
            })
            .unwrap()
            .candidate
            .origin_id
    };
    let names: Vec<&str> = workflows
        .iter()
        .map(|(name, _)| *name)
        .filter(|name| !unauthorized.contains(name))
        .collect();
    let selectors: BTreeMap<_, _> = names
        .iter()
        .map(|name| {
            (
                (*name).to_owned(),
                (origin(name), WorkflowId::new(*name).unwrap()),
            )
        })
        .collect();
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let now: InstantUtc = "2026-12-01T04:00:00Z".parse().unwrap();
    let clock = Arc::new(FakeClock::new(now));
    let mut config = ports(root.clone(), store.clone());
    for (origin, id) in selectors.values() {
        config
            .grants
            .insert((origin.clone(), id.clone()), WorkflowGrants::default());
    }
    let inline = Arc::new(InlineCatalogFactory {
        catalog,
        selectors,
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/handover-request").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Agents),
            monitored_factory: None,
            output: Arc::new(Fixture),
            projector: Arc::new(Fixture),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let base = catalog_execution_factory(
        inline.clone(),
        Arc::new(ServerNativeHost::new(BTreeMap::new())),
        config,
    )
    .unwrap();
    let factory = with_catalog_callees(base, &inline);
    let trusted = factory.resolve("parent", None).unwrap();
    let evidence = json!({"workflow":trusted.definition.authored(), "payloads":trusted.payloads});
    let id = SessionId::new("session").unwrap();
    let snapshot = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id,
        parent_session_id: None,
        workflow_id: WorkflowId::new("parent").unwrap(),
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
                    name: "parent".into(),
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
    let (launcher, _ingress) = work_channel_with_human_authority(
        store.clone(),
        NonZeroUsize::new(1).unwrap(),
        Some(Arc::new(takeover::Human)),
    );
    if bound {
        launcher.bind_callee_preflight(factory.clone());
    }
    let task_id = TaskId::new("task").unwrap();
    let attempt_id = AttemptId::new("attempt").unwrap();
    let decision_id = DecisionId::new("decision").unwrap();
    let input = StartInput {
        task_id: &task_id,
        expected_version: 1,
        attempt_id: &attempt_id,
        decision_id: &decision_id,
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
    };
    let started = if human_rerun {
        launcher.human_full_rerun(input, &takeover::full_rerun(now))
    } else {
        launcher.start(input)
    }
    .map(drop);
    Admitted {
        store,
        factory,
        clock,
        started,
        temp,
    }
}

/// Admit one Work attempt of `parent`, which calls `child`, and execute it.
async fn run_call(child: Value) -> Run {
    let Admitted {
        store,
        factory,
        clock,
        started,
        temp,
    } = admit(child, None, &[], true);
    started.unwrap();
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
        clock: clock.clone(),
    };
    let outcome = tokio::time::timeout(
        Duration::from_secs(20),
        executor.run(
            ClaimedWorkAttempt {
                workflow_name: "parent".into(),
                binding: HandoverRuntimeBinding {
                    task_id: "task".into(),
                    attempt_id: "attempt".into(),
                    session_id: "session".into(),
                    fence: 1,
                    host_id: "host".into(),
                },
                owner: "owner".into(),
                generation: "generation".into(),
                credential: zeroize::Zeroizing::new(vec![2; 32]),
            },
            CancellationToken::new(),
        ),
    )
    .await
    .unwrap();
    Run {
        store,
        factory: executor.factory,
        clock,
        outcome,
        temp,
    }
}

fn children(store: &SqliteStore) -> Vec<SessionSnapshot> {
    let ids: Vec<String> = store
        .transaction(|tx| {
            let mut statement = tx
                .connection()
                .prepare(
                    "SELECT session_id FROM workflow_runtime_snapshots WHERE session_id<>'session'",
                )
                .unwrap();
            Ok(statement
                .query_map([], |row| row.get(0))
                .unwrap()
                .collect::<Result<_, _>>()
                .unwrap())
        })
        .unwrap();
    ids.iter()
        .map(|id| store.load(&SessionId::new(id).unwrap()).unwrap())
        .collect()
}

#[tokio::test]
async fn a_claimed_run_calls_a_catalog_workflow_and_resumes() {
    let child = json!({"id":"child","nodes":[{"id":"a","kind":"agent"}],
        "steps":[{"id":"c","nodeId":"a"}]});
    let run = run_call(child).await;
    let outcome = run.outcome.unwrap();
    assert_eq!(outcome.status, SessionStatus::Completed, "{outcome:?}");
    let steps: Vec<_> = outcome
        .executions
        .iter()
        .map(|execution| execution.step_id.as_str())
        .collect();
    assert_eq!(steps, ["s", "next"]);
    let delivered = outcome
        .messages
        .iter()
        .find(|message| message.to_step_id.as_str() == "next")
        .unwrap();
    assert!(
        delivered.payload.to_string().contains(r#""from":"c""#),
        "{delivered:?}"
    );
    let children = children(&run.store);
    assert_eq!(children.len(), 1);
    assert_eq!(children[0].workflow_id.as_str(), "child");
    assert_eq!(children[0].status, SessionStatus::Completed);
}

/// A callee that asks a person before it returns.
fn asking_child() -> Value {
    json!({"id":"child",
        "nodes":[
            {"id":"h","kind":"plugin","pluginId":"noko/handover-request","version":"1","config":{
                "reason":"userInputRequired",
                "question":{"id":"approval","text":"Approve?","answerSchema":{"type":"object"}},
                "resumeStepId":"d"}},
            {"id":"a","kind":"agent"}],
        "steps":[
            {"id":"c","nodeId":"h","transitions":[{"toStepId":"d"}]},
            {"id":"d","nodeId":"a"}]})
}

#[tokio::test]
async fn a_handover_request_in_a_callee_suspends_the_claimed_root_after_the_call() {
    let run = run_call(asking_child()).await;
    let outcome = run.outcome.unwrap();
    assert_eq!(outcome.status, SessionStatus::Suspended, "{outcome:?}");
    assert_eq!(outcome.current_step_id.as_ref().unwrap().as_str(), "next");
    let request: (String, String, String) = run.store.transaction(|tx| Ok(tx.connection().query_row("SELECT json_extract(payload_json,'$.attemptId'), json_extract(payload_json,'$.authoredEnvelope.reason'), json_extract(payload_json,'$.authoredEnvelope.resumeStepId') FROM work_handover_requests", [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).unwrap())).unwrap();
    assert_eq!(
        request,
        ("attempt".into(), "userInputRequired".into(), "next".into())
    );
    let children = children(&run.store);
    assert_eq!(children[0].status, SessionStatus::Completed);
    assert_eq!(children[0].executions.len(), 2);
}

#[tokio::test]
async fn a_root_failing_after_a_callee_handover_request_retires_the_request_in_its_settlement() {
    let run = run_call(asking_child()).await;
    assert_eq!(
        run.outcome.as_ref().unwrap().status,
        SessionStatus::Suspended
    );
    let pending = |store: &SqliteStore| -> (i64, i64) {
        store
            .transaction(|tx| {
                Ok(tx
                    .connection()
                    .query_row(
                        "SELECT COUNT(*), COALESCE(SUM(consumed),0) FROM work_handover_requests WHERE session_id='session'",
                        [],
                        |row| Ok((row.get(0)?, row.get(1)?)),
                    )
                    .unwrap())
            })
            .unwrap()
    };
    assert_eq!(pending(&run.store), (1, 0));
    let mut root = run.outcome.unwrap();
    root.status = SessionStatus::Failed;
    root.failure_kind = Some(noko_session::FailureKind::AdapterFailure);
    run.store
        .immediate_transaction(|tx| noko_store_sqlite::session::save(tx, &root))
        .unwrap();
    assert_eq!(pending(&run.store), (1, 1));
    let cancelled: bool = run.store.transaction(|tx| Ok(tx.connection().query_row("SELECT json_extract(payload_json,'$.cancelled') FROM work_handover_requests WHERE session_id='session'", [], |row| row.get::<_, i64>(0).map(|v| v != 0)).unwrap())).unwrap();
    assert!(cancelled);
}

/// Rows a Work start writes; a refused one leaves none and keeps the task.
fn assert_nothing_admitted(admitted: &Admitted, reason: &str) {
    let error = admitted.started.as_ref().expect_err("the start is refused");
    let text = error.to_string();
    assert!(text.contains(reason), "{text}");
    admitted
        .store
        .transaction(|tx| {
            for table in [
                "workflow_runtime_snapshots",
                "workflow_execution_owners",
                "workflow_execution_admissions",
                "workflow_session_claims",
                "work_attempts",
                "work_leases",
            ] {
                let rows: i64 = tx
                    .connection()
                    .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                        row.get(0)
                    })
                    .unwrap();
                assert_eq!(rows, 0, "{table}");
            }
            let version: i64 = tx
                .connection()
                .query_row("SELECT version FROM work_tasks", [], |row| row.get(0))
                .unwrap();
            assert_eq!(version, 1);
            Ok(())
        })
        .unwrap();
}

fn leaf_child() -> Value {
    json!({"id":"child","nodes":[{"id":"a","kind":"agent"}],
        "steps":[{"id":"c","nodeId":"a"}]})
}

fn calling_child(entry: &str) -> Value {
    json!({"id":"child","nodes":[{"id":"a","kind":"agent"}],
        "steps":[
            {"id":"c","nodeId":"a","transitions":[{"toWorkflowId":"grand","toStepId":entry,"resumeStepId":"d"}]},
            {"id":"d","nodeId":"a"}]})
}

fn grand(step: Value) -> Value {
    json!({"id":"grand","nodes":[{"id":"a","kind":"agent"}],"steps":[step]})
}

#[tokio::test]
async fn a_sound_grand_callee_is_admitted() {
    let sound = grand(json!({"id":"g","nodeId":"a"}));
    admit(calling_child("g"), Some(sound), &[], true)
        .started
        .unwrap();
}

#[tokio::test]
async fn an_invalid_grand_callee_is_refused_before_any_row() {
    let invalid = grand(json!({"id":"g","nodeId":"a","transitions":[{"toStepId":"ghost"}]}));
    let admitted = admit(calling_child("g"), Some(invalid), &[], true);
    assert_nothing_admitted(&admitted, "external callee admission failed");
}

#[tokio::test]
async fn a_missing_grand_callee_entry_is_refused_before_any_row() {
    let sound = grand(json!({"id":"g","nodeId":"a"}));
    let admitted = admit(calling_child("ghost"), Some(sound), &[], true);
    assert_nothing_admitted(&admitted, "external_callee_missing_entry");
}

#[tokio::test]
async fn an_untimed_grand_callee_is_refused_before_any_row() {
    let timed = grand(json!({"id":"g","nodeId":"a","timeoutMs":60000}));
    let admitted = admit(calling_child("g"), Some(timed), &[], true);
    assert_nothing_admitted(
        &admitted,
        "step timeout requires a verified cancellation contract",
    );
}

#[tokio::test]
async fn an_unauthorized_callee_is_refused_before_any_row() {
    let admitted = admit(leaf_child(), None, &["child"], true);
    assert_nothing_admitted(&admitted, "external callee admission failed");
    let sound = grand(json!({"id":"g","nodeId":"a"}));
    let admitted = admit(calling_child("g"), Some(sound), &["grand"], true);
    assert_nothing_admitted(&admitted, "external callee admission failed");
}

#[tokio::test]
async fn a_calling_workflow_is_refused_while_no_catalog_is_bound() {
    let admitted = admit(leaf_child(), None, &[], false);
    assert_nothing_admitted(&admitted, "callee preflight is not available");
}
