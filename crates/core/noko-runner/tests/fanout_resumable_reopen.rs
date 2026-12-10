#![cfg(unix)]
use noko_clock::FakeClock;
use noko_runner::{
    preflight::PreflightRequest,
    runner::{
        WorkflowRunner,
        execution::{
            FanoutPublication, PublishedStepRoute, SequentialRun, StagedStepOutput,
            StepExecutionDriver, StepFailure, StepPublication,
        },
    },
};
use noko_session::{
    ExecutionId, NestedInvocationStore, RunEndObserver, RunEvent, SessionId, SessionSnapshot,
    SessionStatus, SessionStore, StepExecution,
};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    fanout::{FanoutDeclaration, FanoutFailurePolicy},
    model::{StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::json;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Events(Mutex<Vec<RunEvent>>);
impl RunEndObserver for Events {
    fn on_end(&self, event: &RunEvent) {
        self.0.lock().unwrap().push(event.clone());
    }
}
#[derive(Default)]
struct Driver {
    work: AtomicUsize,
    join: AtomicUsize,
    fail_fast: bool,
    exhaust_epochs: bool,
}
impl StepExecutionDriver for Driver {
    fn max_fanout_concurrency(&self) -> usize {
        1
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let output = match step.step.id.as_str() {
                "src" => json!({"items":["long","short"]}),
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    if self.fail_fast && snapshot.variables["fanout"]["item"] == "short" {
                        return Err(StepFailure::from("synthetic failure".to_owned()));
                    }
                    snapshot.variables["fanout"]["item"].clone()
                }
                "join" => {
                    self.join.fetch_add(1, Ordering::SeqCst);
                    json!({"done":true})
                }
                _ => json!({"ok":true}),
            };
            Ok(StagedStepOutput {
                accepted_output: output,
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
    fn publish_step(
        &self,
        step: &ValidatedStep,
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<StepPublication, String> {
        let next = match step.step.id.as_str() {
            "src" => Some("join"),
            "work" if snapshot.variables["fanout"]["item"] == "long" => Some("middle"),
            "middle" => Some("end"),
            "end" if self.exhaust_epochs => Some("middle"),
            "work" | "end" => Some("join"),
            _ => None,
        };
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: next.map(|s| StepId::new(s).unwrap()),
                transition_label: None,
            },
            deliver_accepted_output: step.step.id.as_str() == "work",
            accepted_review: None,
            fanout: (step.step.id.as_str() == "src").then(|| FanoutPublication {
                declaration: FanoutDeclaration {
                    group_id: Some("g".into()),
                    items_from: Some("/items".into()),
                    failure_policy: Some(if self.fail_fast {
                        FanoutFailurePolicy::FailFast
                    } else {
                        FanoutFailurePolicy::CollectAll
                    }),
                    ..Default::default()
                },
                target_step_id: StepId::new("work").unwrap(),
                external: None,
                read_only: true,
                cross_workflow: false,
            }),
        })
    }
}

#[tokio::test]
async fn max_steps_branch_suspends_and_resumes_same_child() {
    run_scenario(false, false).await;
}

#[tokio::test]
async fn suspended_branch_under_fail_fast_is_cancelled_when_sibling_fails() {
    run_scenario(true, false).await;
}

#[tokio::test]
async fn epoch_cap_terminalizes_with_budget_exceeded() {
    run_scenario(false, true).await;
}

async fn run_scenario(fail_fast: bool, exhaust_epochs: bool) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let policy = if fail_fast {
        FanoutFailurePolicy::FailFast
    } else {
        FanoutFailurePolicy::CollectAll
    };
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"middle","kind":"agent"},{"id":"end","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":policy}}}]})).unwrap()).unwrap();
    let payloads = NodePayloads::new();
    let catalog = PluginCatalog::default();
    let validation = ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    let request = |resume: bool| PreflightRequest {
        definition: definition.clone(),
        payloads: &payloads,
        fresh: !resume,
        resume,
        rerun: false,
        max_steps: Some(2),
        max_loop_iterations: 0,
        stall_recovery: None,
        supports_live_cross_workflow: false,
    };
    let id = SessionId::new("parent").unwrap();
    let now = chrono::Utc::now();
    let initial = SessionSnapshot {
        session_id: id.clone(),
        root_session_id: id.clone(),
        parent_session_id: None,
        workflow_id: definition.authored().id.clone(),
        status: SessionStatus::Created,
        failure_kind: None,
        current_step_id: Some(StepId::new("src").unwrap()),
        created_at: now,
        updated_at: now,
        executions: vec![],
        messages: vec![],
        variables: json!({}),
        recovery_lineage: None,
        metadata: json!({}),
    };
    let driver = Driver {
        fail_fast,
        exhaust_epochs,
        ..Driver::default()
    };
    let events = Arc::new(Events::default());
    let observer: Arc<dyn RunEndObserver> = events.clone();
    let clock = Arc::new(FakeClock::new(now));
    let child_id;
    {
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "gen1").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
            observers: std::slice::from_ref(&observer),
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let held = WorkflowRunner::default()
            .run_sequential_claimed_fresh(
                request(false),
                &validation,
                initial,
                &runtime,
                &store,
                &claim,
            )
            .await
            .unwrap();
        assert_eq!(
            held.status,
            if fail_fast {
                SessionStatus::Failed
            } else {
                SessionStatus::Running
            }
        );
        let entries = store.list_by_parent(&id).unwrap();
        assert_eq!(entries.len(), 2);
        let long = entries
            .iter()
            .find(|e| e.reservation.metadata["index"] == 0)
            .unwrap();
        child_id = long.reservation.child_session_id.clone();
        let child = SessionStore::load(&store, &child_id).unwrap();
        if fail_fast {
            assert_eq!(child.status, SessionStatus::Cancelled);
            assert_eq!(driver.work.load(Ordering::SeqCst), 2);
            assert_eq!(child.metadata["fanoutBudget"]["epoch"], 1);
            assert!(
                events
                    .0
                    .lock()
                    .unwrap()
                    .iter()
                    .any(|event| matches!(event, RunEvent::Handover))
            );
            assert!(long.terminal_receipt_digest.is_some());
            return;
        }
        assert!(long.terminal_receipt_digest.is_none());
        assert_eq!(child.status, SessionStatus::Suspended);
        assert_eq!(
            child.metadata["fanoutSuspension"]["reason"],
            "maxStepsExceeded"
        );
        assert!(
            events
                .0
                .lock()
                .unwrap()
                .iter()
                .filter(|event| matches!(event, RunEvent::Handover))
                .count()
                >= 2
        );
        assert_eq!(driver.work.load(Ordering::SeqCst), 2);
    }
    if exhaust_epochs {
        for epoch in 1..=8 {
            let store = SqliteStore::from_database(schema::open(&path).unwrap());
            let held = SessionStore::load(&store, &id).unwrap();
            store
                .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
                .unwrap();
            let generation = format!("gen-epoch-{epoch}");
            attempt_proof::claim(
                &store,
                &held,
                "owner",
                "demo",
                Some(&json!({})),
                &generation,
            )
            .unwrap();
            let claim = ClaimedStore::bind(&store, &held, "owner", &generation).unwrap();
            let runtime = SequentialRun {
                store: &store,
                clock: clock.clone(),
                driver: &driver,
                observers: std::slice::from_ref(&observer),
                cancel: CancellationToken::new(),
                default_step_timeout_ms: None,
            };
            let result = WorkflowRunner::default()
                .run_sequential_claimed(
                    request(true),
                    &validation,
                    id.clone(),
                    &runtime,
                    &store,
                    &claim,
                )
                .await
                .unwrap();
            let child = SessionStore::load(&store, &child_id).unwrap();
            if epoch == 8 {
                assert_eq!(result.status, SessionStatus::Failed);
                assert_eq!(child.status, SessionStatus::Failed);
                assert_eq!(
                    child.failure_kind,
                    Some(noko_session::FailureKind::BudgetExceeded)
                );
            } else {
                assert_eq!(result.status, SessionStatus::Running);
                assert_eq!(child.status, SessionStatus::Suspended);
            }
        }
        return;
    }
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let held = SessionStore::load(&store, &id).unwrap();
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
        .unwrap();
    attempt_proof::claim(&store, &held, "owner", "demo", Some(&json!({})), "gen2").unwrap();
    let claim = ClaimedStore::bind(&store, &held, "owner", "gen2").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: std::slice::from_ref(&observer),
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential_claimed(
            request(true),
            &validation,
            id.clone(),
            &runtime,
            &store,
            &claim,
        )
        .await
        .unwrap();
    assert_eq!(result.status, SessionStatus::Completed);
    assert_eq!(
        SessionStore::load(&store, &child_id).unwrap().status,
        SessionStatus::Completed
    );
    assert_eq!(driver.work.load(Ordering::SeqCst), 2);
    assert_eq!(driver.join.load(Ordering::SeqCst), 1);
    assert_eq!(
        result
            .messages
            .iter()
            .filter(|m| m.payload.get("fanoutJoin").is_some())
            .count(),
        1
    );
}
