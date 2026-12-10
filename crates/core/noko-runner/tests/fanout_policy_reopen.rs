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
    concurrent_fail_fast: bool,
    policy: Option<noko_workflow::fanout::FanoutFailurePolicy>,
}
impl StepExecutionDriver for Driver {
    fn max_fanout_concurrency(&self) -> usize {
        if self.concurrent_fail_fast { 2 } else { 1 }
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let output = match step.step.id.as_str() {
                "src" => {
                    self.source.fetch_add(1, Ordering::SeqCst);
                    json!({"items":["a","b"]})
                }
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    if self.concurrent_fail_fast && snapshot.variables["fanout"]["item"] == "a" {
                        cancel.cancelled().await;
                        return Err(StepFailure::from("cancelled sibling".to_owned()));
                    }
                    if self.fail_child && snapshot.variables["fanout"]["item"] == "b" {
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
                    items_from: Some("/items".into()),
                    failure_policy: self.policy,
                    concurrency: self.concurrent_fail_fast.then_some(2),
                    ..Default::default()
                },
                target_step_id: StepId::new("work").unwrap(),
                external: None,
                read_only: self.concurrent_fail_fast,
                cross_workflow: false,
            }),
        })
    }
}
struct Interrupt<'a>(&'a dyn ClaimedSessionStore, bool);
impl ClaimedSessionStore for Interrupt<'_> {
    fn verify_local_fanout_wave(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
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
        self.0.read_local_fanout_receipts(a, w)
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
        self.0.pin_local_fanout(a, w)
    }
    fn load_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.load_local_fanout(a, e, g)
    }
    fn recover_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.recover_local_fanout(a, e, g)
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
        if self.1 {
            return Err(StoreError::Backend("injected bind failure".into()));
        }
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
        if self.1 {
            return self.0.publish_local_fanout(a, b, wave);
        }
        Err(StoreError::Backend("injected publication failure".into()))
    }
}

#[tokio::test]
async fn mixed_outcomes_replay_same_decision_for_each_policy() {
    use noko_runner::runner::fanout::policy::{BranchOutcome, settle};
    use noko_session::{FailureKind, NestedInvocationStore};
    use noko_workflow::fanout::FanoutFailurePolicy;
    for (policy, concurrent) in [
        (FanoutFailurePolicy::FailFast, false),
        (FanoutFailurePolicy::CollectAll, false),
        (FanoutFailurePolicy::CollectPartial, false),
        (FanoutFailurePolicy::FailFast, true),
    ] {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = dir.path().canonicalize().unwrap();
        let definition = WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":policy}}}]})).unwrap()).unwrap();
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
            fail_child: true,
            concurrent_fail_fast: concurrent,
            policy: Some(policy),
            ..Driver::default()
        };
        let clock = Arc::new(FakeClock::new(now));
        let (receipts, decision) = {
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
                        initial.clone(),
                        &runtime,
                        &store,
                        &Interrupt(&claim, false)
                    )
                    .await
                    .is_err()
            );
            let entries = store.list_by_parent(&id).unwrap();
            let receipts: Vec<_> = entries
                .iter()
                .map(|entry| entry.terminal_receipt_digest.clone().unwrap())
                .collect();
            let outcomes: Vec<_> = entries
                .iter()
                .map(|entry| {
                    let child =
                        SessionStore::load(&store, &entry.reservation.child_session_id).unwrap();
                    let index = usize::from(child.variables["fanout"]["item"] == "b");
                    BranchOutcome {
                        index,
                        status: child.status,
                        failure_kind: child.failure_kind,
                        output: (index == 0).then(|| json!("a")),
                    }
                })
                .collect();
            assert!(outcomes.iter().any(|outcome| outcome.status
                == if concurrent {
                    SessionStatus::Cancelled
                } else {
                    SessionStatus::Completed
                }));
            assert!(
                outcomes
                    .iter()
                    .any(|outcome| outcome.status == SessionStatus::Failed)
            );
            (receipts, settle(policy, &outcomes))
        };
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        let staged = SessionStore::load(&store, &id).unwrap();
        store
            .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
            .unwrap();
        attempt_proof::claim(&store, &staged, "owner", "demo", Some(&json!({})), "gen2").unwrap();
        let claim = ClaimedStore::bind(&store, &staged, "owner", "gen2").unwrap();
        let runtime = SequentialRun {
            store: &store,
            clock: clock.clone(),
            driver: &driver,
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
                &claim,
            )
            .await
            .unwrap();
        let after = store.list_by_parent(&id).unwrap();
        assert_eq!(
            receipts,
            after
                .iter()
                .map(|entry| entry.terminal_receipt_digest.clone().unwrap())
                .collect::<Vec<_>>()
        );
        let outcomes: Vec<_> = after
            .iter()
            .map(|entry| {
                let child =
                    SessionStore::load(&store, &entry.reservation.child_session_id).unwrap();
                let index = usize::from(child.variables["fanout"]["item"] == "b");
                BranchOutcome {
                    index,
                    status: child.status,
                    failure_kind: child.failure_kind,
                    output: (index == 0).then(|| json!("a")),
                }
            })
            .collect();
        assert_eq!(decision, settle(policy, &outcomes));
        assert_eq!(
            result.status,
            if policy == FanoutFailurePolicy::CollectPartial {
                SessionStatus::Completed
            } else {
                SessionStatus::Failed
            }
        );
        if result.status == SessionStatus::Failed {
            assert_eq!(result.failure_kind, Some(FailureKind::FanoutDispatchFailed));
        }
        assert_eq!(driver.work.load(Ordering::SeqCst), 2);
        let persisted = SessionStore::load(&store, &id).unwrap();
        let reopened_join = persisted
            .messages
            .iter()
            .find_map(|message| message.payload.get("fanoutJoin"))
            .unwrap();
        let fresh_dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(fresh_dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let fresh_store = SqliteStore::from_database(
            schema::open(&fresh_dir.path().canonicalize().unwrap()).unwrap(),
        );
        attempt_proof::create_claimed(&fresh_store, &initial, "owner", "demo", &json!({}), "fresh")
            .unwrap();
        let fresh_claim = ClaimedStore::bind(&fresh_store, &initial, "owner", "fresh").unwrap();
        let fresh_driver = Driver {
            fail_child: true,
            concurrent_fail_fast: concurrent,
            policy: Some(policy),
            ..Driver::default()
        };
        let fresh_runtime = SequentialRun {
            store: &fresh_store,
            clock: clock.clone(),
            driver: &fresh_driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        let fresh = WorkflowRunner::default()
            .run_sequential_claimed_fresh(
                request(false),
                &validation,
                initial,
                &fresh_runtime,
                &fresh_store,
                &fresh_claim,
            )
            .await
            .unwrap();
        let fresh_persisted = SessionStore::load(&fresh_store, &fresh.session_id).unwrap();
        let fresh_join = fresh_persisted
            .messages
            .iter()
            .find_map(|message| message.payload.get("fanoutJoin"))
            .unwrap();
        assert_eq!(reopened_join, fresh_join);
    }
}
