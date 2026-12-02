use noko_runner::runner::fanout::policy::{BranchOutcome, JoinDecision, settle};
use noko_session::{FailureKind, SessionStatus};
use noko_workflow::fanout::FanoutFailurePolicy;
use serde_json::json;

fn branch(index: usize, status: SessionStatus, failure_kind: Option<FailureKind>) -> BranchOutcome {
    BranchOutcome {
        index,
        status,
        failure_kind,
        output: Some(json!(index)),
    }
}

#[test]
fn policy_collect_all_reports_all_and_fails() {
    let outcomes = [
        branch(1, SessionStatus::Failed, Some(FailureKind::AdapterFailure)),
        branch(0, SessionStatus::Completed, None),
    ];
    let JoinDecision::Failed { completed, failed } =
        settle(FanoutFailurePolicy::CollectAll, &outcomes)
    else {
        panic!("failure expected")
    };
    assert_eq!(completed, [outcomes[1].clone()]);
    assert_eq!(failed, [outcomes[0].clone()]);
}

#[test]
fn policy_collect_partial_succeeds_with_completed_subset() {
    let outcomes = [
        branch(2, SessionStatus::Completed, None),
        branch(1, SessionStatus::Failed, Some(FailureKind::AdapterFailure)),
        branch(0, SessionStatus::Completed, None),
    ];
    let JoinDecision::Succeeded { completed, failed } =
        settle(FanoutFailurePolicy::CollectPartial, &outcomes)
    else {
        panic!("partial success expected")
    };
    assert_eq!(
        completed.iter().map(|b| b.index).collect::<Vec<_>>(),
        [0, 2]
    );
    assert_eq!(failed.iter().map(|b| b.index).collect::<Vec<_>>(), [1]);
}

#[test]
fn policy_collect_partial_zero_completed_fails() {
    assert!(matches!(
        settle(FanoutFailurePolicy::CollectPartial, &[]),
        JoinDecision::Failed { .. }
    ));
    assert!(matches!(
        settle(
            FanoutFailurePolicy::CollectPartial,
            &[branch(
                0,
                SessionStatus::Failed,
                Some(FailureKind::AdapterFailure)
            )]
        ),
        JoinDecision::Failed { .. }
    ));
}

#[test]
fn policy_resumable_branch_not_failure_under_all_policies() {
    for policy in [
        FanoutFailurePolicy::FailFast,
        FanoutFailurePolicy::CollectAll,
        FanoutFailurePolicy::CollectPartial,
    ] {
        for pending in [
            branch(0, SessionStatus::Suspended, None),
            branch(
                0,
                SessionStatus::Failed,
                Some(FailureKind::MaxStepsExceeded),
            ),
        ] {
            assert_eq!(
                settle(
                    policy,
                    &[
                        pending,
                        branch(1, SessionStatus::Failed, Some(FailureKind::AdapterFailure))
                    ]
                ),
                JoinDecision::Pending
            );
        }
    }
}

#[test]
fn policy_result_order_input_under_reverse_completion() {
    let outcomes = [
        branch(2, SessionStatus::Completed, None),
        branch(1, SessionStatus::Completed, None),
        branch(0, SessionStatus::Completed, None),
    ];
    let JoinDecision::Succeeded { completed, failed } =
        settle(FanoutFailurePolicy::CollectAll, &outcomes)
    else {
        panic!("success expected")
    };
    assert!(failed.is_empty());
    assert_eq!(
        completed.iter().map(|b| b.index).collect::<Vec<_>>(),
        [0, 1, 2]
    );
}

#[cfg(unix)]
mod runtime {
    use super::*;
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
        ExecutionId, RunEndObserver, RunEvent, SessionId, SessionSnapshot, SessionStore,
        StepExecution,
    };
    use noko_store_sqlite::{
        SqliteStore,
        attempt_proof::{self, ClaimedStore},
        schema,
    };
    use noko_workflow::{
        fanout::FanoutDeclaration,
        model::{StepId, WorkflowDefinition},
        validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
    };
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

    struct Driver {
        policy: FanoutFailurePolicy,
        items: Vec<&'static str>,
        concurrency: u64,
        host_bound: usize,
        active: AtomicUsize,
        peak: AtomicUsize,
        started: Mutex<Vec<String>>,
        cancelled: AtomicUsize,
        completed: Mutex<Vec<String>>,
    }
    impl StepExecutionDriver for Driver {
        fn max_fanout_concurrency(&self) -> usize {
            self.host_bound
        }
        fn execute_and_validate<'a>(
            &'a self,
            step: &'a ValidatedStep,
            snapshot: &'a SessionSnapshot,
            _: &'a ExecutionId,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>>
        {
            Box::pin(async move {
                let output = match step.step.id.as_str() {
                    "src" => json!({"items": self.items}),
                    "work" if snapshot.variables["fanout"]["item"] == "bad" => {
                        self.started.lock().unwrap().push("bad".into());
                        if self.policy == FanoutFailurePolicy::FailFast && self.concurrency > 1 {
                            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
                        }
                        return Err(StepFailure::from("synthetic failure".to_owned()));
                    }
                    "work" => {
                        let item = snapshot.variables["fanout"]["item"].as_str().unwrap();
                        self.started.lock().unwrap().push(item.to_owned());
                        if item == "slow" {
                            tokio::select! {
                                () = cancel.cancelled() => { self.cancelled.fetch_add(1, Ordering::SeqCst); }
                                () = tokio::time::sleep(std::time::Duration::from_secs(2)) => {}
                            }
                        }
                        let active = self.active.fetch_add(1, Ordering::SeqCst) + 1;
                        self.peak.fetch_max(active, Ordering::SeqCst);
                        let delay = if item == "reverse-first" { 80 } else { 30 };
                        tokio::time::sleep(std::time::Duration::from_millis(delay)).await;
                        self.completed.lock().unwrap().push(item.to_owned());
                        self.active.fetch_sub(1, Ordering::SeqCst);
                        snapshot.variables["fanout"]["item"].clone()
                    }
                    _ => json!({"done":true}),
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
            _: &SessionSnapshot,
            _: &StepExecution,
        ) -> Result<StepPublication, String> {
            Ok(StepPublication {
                route: PublishedStepRoute {
                    next_step_id: (step.step.id.as_str() != "join").then(|| {
                        StepId::new(
                            if step.step.id.as_str() == "work" && self.items.contains(&"resumable")
                            {
                                "middle"
                            } else {
                                "join"
                            },
                        )
                        .unwrap()
                    }),
                    transition_label: None,
                },
                deliver_accepted_output: step.step.id.as_str() == "work",
                accepted_review: None,
                fanout: (step.step.id.as_str() == "src").then(|| FanoutPublication {
                    declaration: FanoutDeclaration {
                        group_id: Some("g".into()),
                        items_from: Some("/items".into()),
                        failure_policy: Some(self.policy),
                        concurrency: (self.concurrency != 0).then_some(self.concurrency),
                        item_variable: self.items.contains(&"item_variable").then(|| "item".into()),
                        include_step_outputs: if self.items.contains(&"include_step_outputs") {
                            vec![StepId::new("work").unwrap()]
                        } else {
                            vec![]
                        },
                        dependencies: self.items.contains(&"dependencies").then(|| {
                            serde_json::from_value(
                                json!({"branchIdFrom":"/id","dependsOnFrom":"/deps"}),
                            )
                            .unwrap()
                        }),
                        write_ownership: self
                            .items
                            .contains(&"write_ownership")
                            .then(|| serde_json::from_value(json!({"mode":"read-only"})).unwrap()),
                        change_tracking: self.items.contains(&"change_tracking").then(|| {
                            serde_json::from_value(json!({"pathsFrom":"/paths"})).unwrap()
                        }),
                        ..Default::default()
                    },
                    target_step_id: StepId::new("work").unwrap(),
                    external: self
                        .items
                        .contains(&"external")
                        .then(|| noko_workflow::model::WorkflowId::new("external").unwrap()),
                    read_only: !self.items.contains(&"unsafe"),
                }),
            })
        }
    }

    pub(super) async fn scenario(
        policy: FanoutFailurePolicy,
        items: Vec<&'static str>,
        concurrency: u64,
    ) -> (SessionSnapshot, usize, Vec<String>, usize, Vec<String>) {
        scenario_with_host(policy, items, concurrency, 2).await
    }

    pub(super) async fn scenario_with_host(
        policy: FanoutFailurePolicy,
        items: Vec<&'static str>,
        concurrency: u64,
        host_bound: usize,
    ) -> (SessionSnapshot, usize, Vec<String>, usize, Vec<String>) {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let store =
            SqliteStore::from_database(schema::open(&dir.path().canonicalize().unwrap()).unwrap());
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"middle","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":policy,"concurrency":(concurrency != 0).then_some(concurrency)}}}]})).unwrap()).unwrap();
        let payloads = NodePayloads::new();
        let catalog = PluginCatalog::default();
        let validation = ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        let request = PreflightRequest {
            definition: definition.clone(),
            payloads: &payloads,
            fresh: true,
            resume: false,
            rerun: false,
            max_steps: Some(if items.contains(&"resumable") { 1 } else { 5 }),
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
        attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen")
            .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "gen").unwrap();
        let driver = Driver {
            policy,
            items,
            concurrency,
            host_bound,
            active: AtomicUsize::new(0),
            peak: AtomicUsize::new(0),
            started: Mutex::new(Vec::new()),
            cancelled: AtomicUsize::new(0),
            completed: Mutex::new(Vec::new()),
        };
        let events = Arc::new(Events::default());
        let observer: Arc<dyn RunEndObserver> = events.clone();
        let runtime = SequentialRun {
            store: &store,
            clock: Arc::new(FakeClock::new(now)),
            driver: &driver,
            observers: std::slice::from_ref(&observer),
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let result = WorkflowRunner::default()
            .run_sequential_claimed_fresh(request, &validation, initial, &runtime, &store, &claim)
            .await;
        let snapshot = match result {
            Ok(snapshot) => snapshot,
            Err(error) if driver.items.contains(&"resumable") => {
                assert!(error.to_string().contains("resumable"), "{error}");
                let entries =
                    noko_session::NestedInvocationStore::list_by_parent(&store, &id).unwrap();
                assert_eq!(entries.len(), 1);
                assert!(entries[0].terminal_receipt_digest.is_none());
                let child = store
                    .load(&entries[0].reservation.child_session_id)
                    .unwrap();
                assert_eq!(child.status, SessionStatus::Failed);
                assert_eq!(child.failure_kind, Some(FailureKind::MaxStepsExceeded));
                store.load(&id).unwrap()
            }
            Err(error) if driver.items.contains(&"unsafe") => {
                assert!(
                    error.to_string().contains("concurrency_requires_read_only"),
                    "{error}"
                );
                store.load(&id).unwrap()
            }
            Err(error)
                if driver.items.iter().any(|item| {
                    [
                        "external",
                        "write_ownership",
                        "change_tracking",
                        "dependencies",
                        "item_variable",
                        "include_step_outputs",
                    ]
                    .contains(item)
                }) =>
            {
                let expected = if driver.items[0] == "include_step_outputs" {
                    "step output is missing"
                } else {
                    driver.items[0]
                };
                assert!(error.to_string().contains(expected), "{error}");
                store.load(&id).unwrap()
            }
            Err(error) => panic!("wave failed: {error}"),
        };
        if snapshot.status == SessionStatus::Failed {
            assert_eq!(
                events.0.lock().unwrap().last(),
                Some(&RunEvent::SessionFailed)
            );
        }
        (
            snapshot,
            driver.peak.load(Ordering::SeqCst),
            driver.started.lock().unwrap().clone(),
            driver.cancelled.load(Ordering::SeqCst),
            driver.completed.lock().unwrap().clone(),
        )
    }
}

#[cfg(unix)]
#[tokio::test]
async fn collect_partial_succeeds_with_completed_subset() {
    let (snapshot, _, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectPartial, vec!["good", "bad"], 1).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    let join = &snapshot
        .messages
        .iter()
        .find(|message| message.payload.get("fanoutJoin").is_some())
        .unwrap()
        .payload["fanoutJoin"];
    assert_eq!(join["branches"].as_array().unwrap().len(), 1);
    assert_eq!(join["failedBranches"].as_array().unwrap().len(), 1);
}

#[cfg(unix)]
#[tokio::test]
async fn collect_all_reports_all_and_fails() {
    let (snapshot, _, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["good", "bad"], 1).await;
    assert_eq!(snapshot.status, SessionStatus::Failed);
    assert_eq!(
        snapshot.failure_kind,
        Some(FailureKind::FanoutDispatchFailed)
    );
    let join = &snapshot
        .messages
        .iter()
        .find(|message| message.payload.get("fanoutJoin").is_some())
        .expect("failed join must retain results")
        .payload["fanoutJoin"];
    let branches = join["branches"].as_array().unwrap();
    assert_eq!(branches.len(), 2);
    assert_eq!(branches[0]["status"], "completed");
    assert_eq!(branches[1]["status"], "failed");
}

#[cfg(unix)]
#[tokio::test]
async fn collect_partial_zero_completed_fails() {
    for items in [vec![], vec!["bad"]] {
        let (snapshot, _, _, _, _) =
            runtime::scenario(FanoutFailurePolicy::CollectPartial, items, 1).await;
        assert_eq!(snapshot.status, SessionStatus::Failed);
        assert_eq!(
            snapshot.failure_kind,
            Some(FailureKind::FanoutDispatchFailed)
        );
    }
}

#[cfg(unix)]
#[tokio::test]
async fn concurrency_two_respects_semaphore() {
    let (snapshot, peak, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["a", "b", "c"], 2).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(peak, 2);
}

#[cfg(unix)]
#[tokio::test]
async fn absent_concurrency_serializes_write_capable_branches() {
    let (snapshot, peak, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["unsafe", "b", "c"], 0).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(peak, 1);
}

#[cfg(unix)]
#[tokio::test]
async fn concurrency_is_limited_by_runner_and_branch_count() {
    let (snapshot, peak, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["a", "b", "c"], 3).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(peak, 2);
    let (snapshot, peak, _, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["a"], 3).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(peak, 1);
}

#[cfg(unix)]
#[tokio::test]
async fn fail_fast_cancels_siblings_and_fails_join() {
    let (snapshot, _, started, cancelled, _) = runtime::scenario(
        FanoutFailurePolicy::FailFast,
        vec!["bad", "slow", "late"],
        2,
    )
    .await;
    assert_eq!(snapshot.status, SessionStatus::Failed);
    assert_eq!(
        snapshot.failure_kind,
        Some(FailureKind::FanoutDispatchFailed)
    );
    assert!(started.contains(&"slow".to_owned()));
    assert_eq!(cancelled, 1);
    assert!(!started.contains(&"late".to_owned()));
    let join = &snapshot
        .messages
        .iter()
        .find(|message| message.payload.get("fanoutJoin").is_some())
        .unwrap()
        .payload["fanoutJoin"];
    assert!(
        join["branches"]
            .as_array()
            .unwrap()
            .iter()
            .any(|branch| branch["status"] == "cancelled")
    );
}

#[cfg(unix)]
#[tokio::test]
async fn fail_fast_starts_no_branch_after_failure() {
    let (snapshot, _, started, _, _) = runtime::scenario(
        FanoutFailurePolicy::FailFast,
        vec!["bad", "slow", "late"],
        2,
    )
    .await;
    assert_eq!(snapshot.status, SessionStatus::Failed);
    assert!(started.contains(&"bad".to_owned()));
    assert!(started.contains(&"slow".to_owned()));
    assert!(!started.contains(&"late".to_owned()));
}

#[cfg(unix)]
#[tokio::test]
async fn result_order_input_under_reverse_completion() {
    let (snapshot, _, _, _, completed) = runtime::scenario(
        FanoutFailurePolicy::CollectAll,
        vec!["reverse-first", "reverse-second"],
        2,
    )
    .await;
    assert_eq!(completed, ["reverse-second", "reverse-first"]);
    let join = &snapshot
        .messages
        .iter()
        .find(|message| message.payload.get("fanoutJoin").is_some())
        .unwrap()
        .payload["fanoutJoin"];
    assert_eq!(join["branches"][0]["item"], "reverse-first");
    assert_eq!(join["branches"][1]["item"], "reverse-second");
}

#[cfg(unix)]
#[tokio::test]
async fn concurrency_requires_read_only_branches() {
    let (_, _, started, _, _) =
        runtime::scenario(FanoutFailurePolicy::CollectAll, vec!["unsafe", "a"], 2).await;
    assert!(started.is_empty());
}

#[cfg(unix)]
#[path = "local_fanout_execution.rs"]
mod reopen_harness;

#[cfg(unix)]
#[tokio::test]
async fn reopen_after_p3_replays_identical_decision() {
    reopen_harness::reopen_scenario(true, false).await;
    reopen_harness::reopen_scenario(false, false).await;
}

#[cfg(unix)]
#[tokio::test]
async fn unsupported_fields_still_rejected_before_effects() {
    for field in [
        "external",
        "write_ownership",
        "change_tracking",
        "include_step_outputs",
    ] {
        let (_, _, started, _, _) =
            runtime::scenario(FanoutFailurePolicy::CollectAll, vec![field], 1).await;
        assert!(started.is_empty(), "effects occurred for {field}");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn resumable_branch_not_failure_under_all_policies() {
    for policy in [
        FanoutFailurePolicy::FailFast,
        FanoutFailurePolicy::CollectAll,
        FanoutFailurePolicy::CollectPartial,
    ] {
        let (parent, _, _, _, _) = runtime::scenario(policy, vec!["resumable"], 1).await;
        assert_eq!(parent.status, SessionStatus::Running);
    }
}

#[cfg(unix)]
#[tokio::test]
async fn zero_host_bound_runs_serially() {
    let (snapshot, peak, _, _, _) =
        runtime::scenario_with_host(FanoutFailurePolicy::CollectAll, vec!["a", "b"], 2, 0).await;
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert_eq!(peak, 1);
}
