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
    ClaimedSessionStore, ExecutionId, SessionId, SessionSnapshot, SessionStatus, SessionStore,
    StepExecution, StoreError,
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
use serde_json::json;
use std::{
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Driver {
    source: AtomicUsize,
    work: AtomicUsize,
    join: AtomicUsize,
    fail_child: bool,
    drift: bool,
    policy: Option<noko_workflow::fanout::FanoutFailurePolicy>,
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
                "src" => {
                    self.source.fetch_add(1, Ordering::SeqCst);
                    if self.fail_child {
                        json!({"items":[{"id":"a","deps":[]},{"id":"b","deps":["a"]},{"id":"c","deps":[]}]})
                    } else {
                        json!({"items":[{"id":"a","deps":[]},{"id":"b","deps":["a"]}]})
                    }
                }
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    if self.fail_child && snapshot.variables["fanout"]["item"]["id"] == "a" {
                        return Err(StepFailure::from("injected child failure".to_owned()));
                    }
                    snapshot.variables["fanout"]["item"].clone()
                }
                "join" => {
                    self.join.fetch_add(1, Ordering::SeqCst);
                    json!({"done":true})
                }
                _ => unreachable!(),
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
        let next = match step.step.id.as_str() {
            "src" | "work" => Some(StepId::new("join").unwrap()),
            _ => None,
        };
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: next,
                transition_label: None,
            },
            deliver_accepted_output: step.step.id.as_str() == "work",
            accepted_review: None,
            fanout: (step.step.id.as_str() == "src").then(|| FanoutPublication {
                declaration: FanoutDeclaration {
                    group_id: Some("g".into()),
                    items_from: Some(if self.drift { "/missing" } else { "/items" }.into()),
                    failure_policy: self.policy,
                    dependencies: Some(
                        serde_json::from_value(if self.drift {
                            json!({"branchIdFrom":"/different","dependsOnFrom":"/other"})
                        } else {
                            json!({"branchIdFrom":"/id","dependsOnFrom":"/deps"})
                        })
                        .unwrap(),
                    ),
                    concurrency: None,
                    ..Default::default()
                },
                target_step_id: StepId::new("work").unwrap(),
                external: None,
                read_only: false,
                cross_workflow: false,
            }),
        })
    }
}
struct Interrupt<'a>(&'a dyn ClaimedSessionStore, u8);
impl ClaimedSessionStore for Interrupt<'_> {
    fn verify_local_fanout_wave(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        if self.1 == 2 {
            return Err(StoreError::Backend("interrupt before admission".into()));
        }
        self.0.verify_local_fanout_wave(a, w)
    }
    fn read_local_fanout_receipts(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<
        Vec<(
            noko_session::InvocationKey,
            noko_session::LocalFanoutReceipt,
        )>,
        StoreError,
    > {
        let receipts = self.0.read_local_fanout_receipts(a, w)?;
        if self.1 == 1 && !receipts.is_empty() {
            return Err(StoreError::Backend("interrupt after round".into()));
        }
        Ok(receipts)
    }
    fn skip_local_fanout_branch(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.skip_local_fanout_branch(a, w, k, r)
    }
    fn fence_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        reason: &str,
    ) -> Result<(), StoreError> {
        self.0.fence_local_fanout(a, w, reason)
    }
    fn hold_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.hold_local_fanout(a, w)
    }

    fn save_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.save_claimed(a, b)
    }
    fn release_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.release_claimed(a, b)
    }
    fn transfer_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.transfer_claimed(a, b, e)
    }
    fn settle_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
    ) -> Result<(), StoreError> {
        self.0.settle_claimed(a, b, e, r)
    }
    fn publish_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
        v: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.0.publish_claimed(a, b, e, r, v)
    }
    fn pin_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        if self.1 == 3 {
            return Err(StoreError::Backend("interrupt before pin".into()));
        }
        self.0.pin_local_fanout(a, w)
    }
    fn load_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        let mut wave = self.0.load_local_fanout(a, e, g)?;
        if self.1 == 5 {
            for branch in &mut wave.branches {
                branch.reservation.metadata["dispatchVersion"] = json!(1);
            }
        }
        Ok(wave)
    }
    fn recover_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        let mut wave = self.0.recover_local_fanout(a, e, g)?;
        if self.1 == 5 {
            for branch in &mut wave.branches {
                branch.reservation.metadata["dispatchVersion"] = json!(1);
            }
        }
        Ok(wave)
    }
    fn reserve_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.reserve_local_fanout(a, w, k)
    }
    fn admit_local_fanout_child(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        self.0.admit_local_fanout_child(a, w, k, c, g)
    }
    fn bind_local_fanout_child<'s>(
        &'s self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<Box<dyn ClaimedSessionStore + 's>, StoreError> {
        self.0.bind_local_fanout_child(a, w, k, c, g)
    }
    fn settle_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.settle_local_fanout(a, w, k, r)
    }
    fn publish_local_fanout(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.publish_local_fanout(a, b, wave)
    }
}

async fn run_scenario(policy: noko_workflow::fanout::FanoutFailurePolicy, fail: bool) {
    use noko_session::NestedInvocationStore;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]})).unwrap()).unwrap();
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
        max_steps: Some(5),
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
        fail_child: fail,
        policy: Some(policy),
        ..Driver::default()
    };
    let clock = Arc::new(FakeClock::new(now));
    {
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "gen1").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        assert!(
            WorkflowRunner::default()
                .run_sequential_claimed_fresh(
                    request(false),
                    &validation,
                    initial,
                    &runtime,
                    &store,
                    &Interrupt(&claim, 1)
                )
                .await
                .is_err()
        );
        assert_eq!(
            driver.work.load(Ordering::SeqCst),
            if fail && policy != noko_workflow::fanout::FanoutFailurePolicy::FailFast {
                2
            } else {
                1
            }
        );
        let entries = store.list_by_parent(&id).unwrap();
        assert_eq!(
            entries
                .iter()
                .filter(|e| e.terminal_receipt_digest.is_some())
                .count(),
            if fail { 2 } else { 1 }
        );
    }
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let staged = SessionStore::load(&store, &id).unwrap();
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
        .unwrap();
    attempt_proof::claim(&store, &staged, "owner", "demo", Some(&json!({})), "gen2").unwrap();
    let claim = ClaimedStore::bind(&store, &staged, "owner", "gen2").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock,
        driver: &driver,
        observers: &[],
        cancel: CancellationToken::new(),
        default_step_timeout_ms: None,
    };
    let result = WorkflowRunner::default()
        .run_sequential_claimed(request(true), &validation, id, &runtime, &store, &claim)
        .await
        .unwrap();
    assert_eq!(
        result.status,
        if fail && policy != noko_workflow::fanout::FanoutFailurePolicy::CollectPartial {
            SessionStatus::Failed
        } else {
            SessionStatus::Completed
        }
    );
    assert_eq!(
        driver.work.load(Ordering::SeqCst),
        if fail && policy == noko_workflow::fanout::FanoutFailurePolicy::FailFast {
            1
        } else {
            2
        }
    );
    let join = result
        .messages
        .iter()
        .find_map(|m| m.payload.get("fanoutJoin"))
        .unwrap();
    let mut entries = join["branches"].as_array().unwrap().clone();
    if let Some(failed) = join.get("failedBranches") {
        entries.extend(failed.as_array().unwrap().iter().cloned());
    }
    entries.sort_by_key(|entry| entry["index"].as_u64().unwrap());
    let expected = if !fail {
        vec![("a", "completed"), ("b", "completed")]
    } else if policy == noko_workflow::fanout::FanoutFailurePolicy::FailFast {
        vec![("a", "failed"), ("b", "skipped"), ("c", "cancelled")]
    } else {
        vec![("a", "failed"), ("b", "skipped"), ("c", "completed")]
    };
    assert_eq!(entries.len(), expected.len());
    for (entry, (id, status)) in entries.iter().zip(expected) {
        assert_eq!(entry["branchId"], id);
        assert_eq!(entry["status"], status);
        if id == "b" && fail {
            assert_eq!(entry["blockedBy"], json!(["a"]));
        }
    }
    if fail && policy == noko_workflow::fanout::FanoutFailurePolicy::CollectPartial {
        assert_eq!(join["failedBranches"].as_array().unwrap().len(), 2);
        assert_eq!(join["failedBranches"][0]["branchId"], "a");
        assert_eq!(join["failedBranches"][1]["branchId"], "b");
    }
    assert_eq!(
        driver.join.load(Ordering::SeqCst),
        usize::from(result.status == SessionStatus::Completed)
    );
}
#[tokio::test]
async fn dependency_waves_run_in_order_across_reopen() {
    run_scenario(
        noko_workflow::fanout::FanoutFailurePolicy::CollectAll,
        false,
    )
    .await;
}
#[tokio::test]
async fn failed_dependency_fail_fast() {
    run_scenario(noko_workflow::fanout::FanoutFailurePolicy::FailFast, true).await;
}
#[tokio::test]
async fn failed_dependency_collect_all() {
    run_scenario(noko_workflow::fanout::FanoutFailurePolicy::CollectAll, true).await;
}
#[tokio::test]
async fn failed_dependency_collect_partial() {
    run_scenario(
        noko_workflow::fanout::FanoutFailurePolicy::CollectPartial,
        true,
    )
    .await;
}

async fn reservation_interruption(mode: u8) {
    use noko_session::NestedInvocationStore;
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]})).unwrap()).unwrap();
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
        max_steps: Some(5),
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
    let driver = Driver::default();
    let clock = Arc::new(FakeClock::new(now));
    {
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        attempt_proof::create_claimed(&store, &initial, "owner", "demo", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(&store, &initial, "owner", "gen1").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        assert!(
            WorkflowRunner::default()
                .run_sequential_claimed_fresh(
                    request(false),
                    &validation,
                    initial,
                    &runtime,
                    &store,
                    &Interrupt(&claim, if mode == 4 || mode == 5 { 2 } else { mode })
                )
                .await
                .is_err()
        );
        assert_eq!(driver.work.load(Ordering::SeqCst), 0);
        let entries = store.list_by_parent(&id).unwrap();
        if mode == 3 {
            assert!(entries.is_empty());
        }
        if mode != 3 {
            assert_eq!(entries.len(), 2);
        }
        if mode == 4 {
            store
                .immediate_transaction(|tx| {
                    noko_store_sqlite::journal::require_recovery_with_reason(
                        tx,
                        &entries[0].reservation.key,
                        "injected",
                    )
                })
                .unwrap();
        }
    }
    for generation in ["gen2", "gen3"] {
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        let staged = SessionStore::load(&store, &id).unwrap();
        store
            .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
            .unwrap();
        attempt_proof::claim(
            &store,
            &staged,
            "owner",
            "demo",
            Some(&json!({})),
            generation,
        )
        .unwrap();
        let claim = ClaimedStore::bind(&store, &staged, "owner", generation).unwrap();
        let changed = Driver {
            drift: mode == 2 && generation == "gen2",
            ..Driver::default()
        };
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &changed,
            observers: &[],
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
                &Interrupt(&claim, if mode == 5 { 5 } else { 0 }),
            )
            .await;
        if mode == 5 {
            let error = result.unwrap_err();
            assert!(error.to_string().contains("pre-v2"), "{error}");
            assert_eq!(changed.work.load(Ordering::SeqCst), 0);
            break;
        }
        if mode == 3 {
            assert_eq!(result.unwrap().status, SessionStatus::Completed);
            assert_eq!(changed.work.load(Ordering::SeqCst), 2);
            assert_eq!(changed.join.load(Ordering::SeqCst), 1);
            assert_eq!(store.list_by_parent(&id).unwrap().len(), 2);
            break;
        }
        let error = result.unwrap_err();
        if mode == 2 && generation == "gen2" {
            assert!(
                error.to_string().contains("fanout declaration drift"),
                "{error}"
            );
        }
        assert_eq!(changed.work.load(Ordering::SeqCst), 0);
        let entries = store.list_by_parent(&id).unwrap();
        if mode == 2 {
            assert!(
                entries
                    .iter()
                    .all(|e| e.recovery_reason.as_deref() == Some("fanout_declaration_drift"))
            );
        }
        assert!(
            entries
                .iter()
                .all(|e| SessionStore::load(&store, &e.reservation.child_session_id).is_err())
        );
        assert!(
            SessionStore::load(&store, &id).unwrap().executions[0]
                .pending_route_publication()
                .is_some()
        );
    }
}
#[tokio::test]
async fn drift_after_reservation_fences() {
    reservation_interruption(2).await;
}
#[tokio::test]
async fn whole_wave_barrier_blocks_on_fenced_member() {
    reservation_interruption(4).await;
}
#[tokio::test]
async fn pin_interrupted_before_commit_has_no_child_effects() {
    reservation_interruption(3).await;
}

#[tokio::test]
async fn legacy_pinned_wave_fails_closed_before_admission() {
    reservation_interruption(5).await;
}
