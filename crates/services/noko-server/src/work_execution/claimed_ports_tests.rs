use super::*;
use noko_clock::InstantUtc;
use noko_session::{SessionId, SessionSnapshot, SessionStatus};
use noko_sqlitex::turso::params;
use noko_store_sqlite::schema;
use noko_work::{
    enums::TaskState,
    ids::{AttemptId, DecisionId, IntentId, TaskId},
    model::{TaskPlan, WorkflowReference},
    placement::resolver::{Host, Requirement},
    task::Task,
    workstore::{schema as work_schema, start::StartInput},
};
use noko_workflow::model::{StepId, WorkflowDefinition, WorkflowId};
use serde_json::json;
use std::{num::NonZeroUsize, os::unix::fs::PermissionsExt, sync::Arc};

struct Fixture {
    root: std::path::PathBuf,
    store: Arc<SqliteStore>,
    task: TaskId,
    attempt: AttemptId,
    decision: DecisionId,
    snapshot: SessionSnapshot,
    evidence: serde_json::Value,
    host: Host,
    requirements: Vec<Requirement>,
    now: InstantUtc,
}
impl Fixture {
    fn new(ready: bool) -> Self {
        let root =
            std::env::temp_dir().join(format!("noko-claimed-ports-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root).unwrap();
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let root = root.canonicalize().unwrap();
        let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let now: InstantUtc = "2026-12-01T04:00:00Z".parse().unwrap();
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"workflow","nodes":[{"id":"start","kind":"agent"}],"steps":[{"id":"start","nodeId":"start"}]})).unwrap()).unwrap();
        let evidence = json!({"workflow": definition.authored(), "payloads": {}});
        let session = SessionId::new("session").unwrap();
        let snapshot = SessionSnapshot {
            session_id: session.clone(),
            root_session_id: session,
            parent_session_id: None,
            workflow_id: WorkflowId::new("workflow").unwrap(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: Some(StepId::new("start").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let host = Host {
            host_id: "host".into(),
            observed_at_ms: now.timestamp_millis(),
            capacity: Some(1),
            traits: Default::default(),
            plugins: Default::default(),
            backends: Default::default(),
        };
        let requirements = vec![Requirement {
            id: "workflow".into(),
            required_traits: Default::default(),
            plugin: None,
            backend: None,
        }];
        store
            .immediate_transaction(|tx| {
                work_schema::initialize(tx, &root.join("runtime-message-log.sqlite")).unwrap();
                let mut task = Task::new(
                    TaskId::new("task").unwrap(),
                    IntentId::new("intent").unwrap(),
                    "test".into(),
                    "test".into(),
                );
                task.state = if ready {
                    TaskState::Ready
                } else {
                    TaskState::Draft
                };
                task.plan = Some(TaskPlan::Workflow {
                    workflow: WorkflowReference {
                        name: "workflow".into(),
                        scope: None,
                        workflow_definition_dir: None,
                    },
                });
                tx.connection()
                    .execute("INSERT INTO work_intents VALUES('intent','{}')", [])
                    .unwrap();
                tx.connection()
                    .execute(
                        "INSERT INTO work_tasks VALUES('task','intent',1,0,?1,?2)",
                        params![
                            if ready { "ready" } else { "draft" },
                            serde_json::to_string(&task).unwrap(),
                        ],
                    )
                    .unwrap();
                Ok(())
            })
            .unwrap();
        Self {
            root,
            store,
            task: TaskId::new("task").unwrap(),
            attempt: AttemptId::new("attempt").unwrap(),
            decision: DecisionId::new("decision").unwrap(),
            snapshot,
            evidence,
            host,
            requirements,
            now,
        }
    }
    fn input(&self) -> StartInput<'_> {
        StartInput {
            task_id: &self.task,
            expected_version: 1,
            attempt_id: &self.attempt,
            decision_id: &self.decision,
            snapshot: &self.snapshot,
            workflow_evidence: &self.evidence,
            owner: "owner",
            local_host: &self.host,
            workers: &[],
            requirements: &self.requirements,
            placement_maximum_age_ms: 300_000,
            claim_generation: "generation",
            launch_token: &[1; 32],
            lease_credential: &[2; 32],
            now: self.now,
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

#[test]
fn admit_start_matches_launcher_admission() {
    let first = Fixture::new(true);
    let second = Fixture::new(true);
    let claim = admit_start(&first.store, first.input()).unwrap();
    let (launcher, _ingress) = work_channel(second.store.clone(), NonZeroUsize::new(1).unwrap());
    let _receiver = launcher.start(second.input()).unwrap();
    let evidence = |f: &Fixture| {
        f.store.transaction(|tx| Ok(tx.connection().query_row("SELECT CAST(admission_json AS TEXT) FROM workflow_execution_admissions WHERE session_id='session'", [], |row| row.get::<_, String>(0)).unwrap())).unwrap()
    };
    assert_eq!(evidence(&first), evidence(&second));
    assert_eq!(claim.binding.host_id, "host");
    assert_eq!(claim.owner, "owner");
}
#[test]
fn admit_start_rejects_non_ready_task() {
    let fixture = Fixture::new(false);
    assert!(admit_start(&fixture.store, fixture.input()).is_err());
}

mod takeover_fixtures {

    use super::*;

    use std::{
        future::Future, num::NonZeroUsize, os::unix::fs::PermissionsExt, pin::Pin, sync::Arc,
    };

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
        validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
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
    async fn prepare_takeover_resolves_source_owner() {
        graphql_request_during_step(false, false).await;
    }

    fn now() -> InstantUtc {
        "2026-12-01T04:00:00Z".parse().unwrap()
    }

    #[tokio::test]
    async fn prepare_takeover_rejects_wrong_host_and_replay() {
        graphql_request_during_step(false, false).await;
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
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"workflow","nodes":[{"id":"start","kind":"agent"},{"id":"next","kind":"agent"}],"steps":[{"id":"start","nodeId":"start","transitions":[{"toStepId":"next"}]},{"id":"next","nodeId":"next"}]})).unwrap()).unwrap();
        let payloads = NodePayloads::new();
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
        let (launcher, ingress) = super::work_channel_with_human_authority(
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
            ) -> Result<noko_session::ProjectedAttachment, noko_session::ProjectionError>
            {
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
        struct Factory {
            definition: WorkflowDefinition,
            payloads: NodePayloads,
            clock: Arc<dyn noko_clock::Clock>,
            driver: Arc<BlockingDriver>,
        }
        impl noko_graphql::execution::ExecutionFactory for Factory {
            fn resolve(
                &self,
                _: &str,
                _: Option<&str>,
            ) -> Result<
                noko_graphql::execution::TrustedWorkflow,
                noko_graphql::execution::ExecutionRejection,
            > {
                Ok(noko_graphql::execution::TrustedWorkflow {
                    name: "workflow".into(),
                    definition: self.definition.clone(),
                    payloads: self.payloads.clone(),
                    catalog: PluginCatalog::default(),
                    actions: vec![],
                    max_loop_iterations: 0,
                })
            }
            fn driver(
                &self,
                workflow: &noko_workflow::validate::ValidatedWorkflow,
                _: &NodePayloads,
            ) -> Result<
                noko_runner::dispatch::driver::DispatchDriver,
                noko_graphql::execution::ExecutionRejection,
            > {
                use noko_runner::dispatch::driver::{DispatchDriver, DispatchNode};
                Ok(DispatchDriver {
                    workflow: Arc::new(workflow.clone()),
                    nodes: workflow
                        .steps
                        .iter()
                        .map(|step| (step.step.node_id.clone(), DispatchNode::Monitored))
                        .collect(),
                    monitored: self.driver.clone(),
                    clock: self.clock.clone(),
                    output: self.driver.clone(),
                    projector: Arc::new(Projector),
                    plugin_resolver: None,
                    plugin_executor: None,
                    distributed: None,
                })
            }
        }
        let executor = ClaimedWorkExecutor {
            factory: Arc::new(Factory {
                definition: definition.clone(),
                payloads: payloads.clone(),
                clock: clock.clone(),
                driver: driver.clone(),
            }),
            host: runtime_host.clone(),
            store: store.clone(),
            clock: clock.clone(),
        };
        let shutdown = CancellationToken::new();
        let work_shutdown = shutdown.clone();
        let work = tokio::spawn(async move { ingress.drive(executor, work_shutdown).await });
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
            work.await.unwrap();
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
            tokio::time::timeout(std::time::Duration::from_secs(10), launcher.sender.closed())
                .await
                .expect("shutdown must close ingress while work is running");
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
        work.await.unwrap();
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
        let grant = |binding| TakeoverGrant {
            workflow_name: "workflow".into(),
            binding,
            generation: "successor-generation".into(),
            credential: zeroize::Zeroizing::new(token.clone()),
        };
        let prepared = prepare_takeover(&reopened, grant(successor.clone()), now()).unwrap();
        assert_eq!(prepared.owner, "owner");
        let mut wrong_host = successor.clone();
        wrong_host.host_id = "other".into();
        assert!(prepare_takeover(&reopened, grant(wrong_host), now()).is_err());
        let replay_binding = successor.clone();
        let capability = host
            .register_direct(successor.clone(), driver.clone())
            .unwrap();
        let publisher =
            RuntimeEvidencePublisher::new_direct(capability, successor, reopened.clone());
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
                zeroize::Zeroizing::new(token.clone()),
                "owner",
                "successor-generation",
            )
            .await
            .unwrap();
        assert_eq!(resumed.status, SessionStatus::Completed);
        assert!(prepare_takeover(&reopened, grant(replay_binding), now()).is_err());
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
}
