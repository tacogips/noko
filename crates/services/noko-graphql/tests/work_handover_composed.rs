#![cfg(unix)]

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
    workstore::{
        schema as work_schema,
        start::{self, StartInput},
    },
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
async fn production_composed_work_handover() {
    graphql_request_during_step(false).await;
}

#[tokio::test]
async fn production_composed_immediate_cancellation() {
    graphql_request_during_step(true).await;
}

fn now() -> InstantUtc {
    "2026-12-01T04:00:00Z".parse().unwrap()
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
            start::reserve_and_admit(
                tx,
                StartInput {
                    task_id: &TaskId::new("task").unwrap(),
                    expected_version: 1,
                    attempt_id: &AttemptId::new("attempt").unwrap(),
                    decision_id: &DecisionId::new("decision").unwrap(),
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
                },
            )
            .unwrap();
            Ok(())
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
    assert_eq!(
        result.metadata,
        json!({"_nokoWorkDefaultTimeout": {"version":1,"mode":"none"}})
    );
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
    reopened
        .immediate_transaction(|tx| {
            use noko_work::workstore::report::{self, ReportInput};
            let id = AttemptId::new("attempt").unwrap();
            let (_, mut candidate) = report::read_suspension_candidate(tx, &id, 1, now())
                .unwrap()
                .unwrap();
            candidate.contract.properties.insert(
                "variables".into(),
                json!({"synthetic-rejected-sentinel":"synthetic-rejected-sentinel"}),
            );
            candidate = candidate.sealed().unwrap();
            assert!(
                report::stage_suspension(
                    tx,
                    &ReportInput {
                        attempt_id: &id,
                        fence: 1,
                        lease_credential: b"01234567890123456789012345678901",
                        snapshot: &result,
                        deliverables: &[],
                        handover: Some(&candidate),
                        now: now(),
                    }
                )
                .is_err()
            );
            Ok(())
        })
        .unwrap();
    let report = reopened_schema.execute(Request::new("mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState handoverId errors { code } } }").variables(async_graphql::Variables::from_json(json!({"input":{"attemptId":"attempt","token":URL_SAFE_NO_PAD.encode(b"01234567890123456789012345678901"),"snapshot":result,"deliverables":[]}}))).data(actor())).await;
    assert!(report.errors.is_empty(), "{:?}", report.errors);
    let report = report.data.into_json().unwrap();
    assert!(!report.to_string().contains("synthetic-rejected-sentinel"));
    assert_eq!(report["reportAttempt"]["errors"], json!([]));
    assert_eq!(report["reportAttempt"]["taskState"], "waiting");
    let handover_id = report["reportAttempt"]["handoverId"].as_str().unwrap();
    reopened.transaction(|tx| {
        let leaks: i64 = tx.connection().query_row(
            "SELECT (SELECT count(*) FROM work_evidence WHERE id LIKE 'evidence-suspension-candidate-%' AND instr(payload_json, 'synthetic-rejected-sentinel') > 0) + (SELECT count(*) FROM work_handovers WHERE instr(payload_json, 'synthetic-rejected-sentinel') > 0)", [], |row| row.get(0),
        ).unwrap();
        assert_eq!(leaks, 0);
        Ok(())
    }).unwrap();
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
    let report_token = takeover["heartbeatToken"].as_str().unwrap().to_owned();
    let token = URL_SAFE_NO_PAD.decode(&report_token).unwrap();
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
    assert_eq!(resumed.metadata, result.metadata);
    assert_eq!(resumed.variables, result.variables);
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
    // A new host has no in-memory registry entry for this successor. Only the
    // exact durable terminal snapshot is eligible for reconciliation.
    let fresh_provider = Arc::new(HostTaskHandoverProvider::new(
        root.clone(),
        reopened.clone(),
        Arc::new(crate::host()),
        clock.clone(),
        NonZeroUsize::new(2).unwrap(),
    ));
    let fresh_schema = Schema::build(
        HandoverQuery(fresh_provider.clone()),
        HandoverMutation(fresh_provider),
        EmptySubscription,
    )
    .finish();
    let report_query = "mutation($input:ReportAttemptInput!) { reportAttempt(input:$input) { taskState errors { code } } }";
    let mut forged = resumed.clone();
    forged.variables = json!({"forged": true});
    let send = |snapshot: &SessionSnapshot| {
        Request::new(report_query)
            .variables(async_graphql::Variables::from_json(json!({"input": {
                "attemptId": takeover["attemptId"], "token": report_token,
                "snapshot": snapshot, "deliverables": []
            }})))
            .data(actor())
    };
    let denied = fresh_schema
        .execute(send(&forged))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(denied["reportAttempt"]["errors"][0]["code"], "conflict");
    let accepted = fresh_schema
        .execute(send(&resumed))
        .await
        .data
        .into_json()
        .unwrap();
    assert_eq!(accepted["reportAttempt"]["errors"], json!([]));
    assert!(accepted["reportAttempt"]["taskState"].is_string());
    drop(fresh_schema);
    drop(reopened_schema);
    drop(reopened);
    std::fs::remove_dir_all(root).unwrap();
}
