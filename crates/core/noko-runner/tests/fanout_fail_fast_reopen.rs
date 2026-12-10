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

#[tokio::test]
async fn failed_receipt_and_running_child_cancel_after_reopen() {
    assert_orphan_cancelled_after_reopen(SessionStatus::Running).await;
}

#[tokio::test]
async fn failed_receipt_and_created_child_cancel_after_reopen() {
    assert_orphan_cancelled_after_reopen(SessionStatus::Created).await;
}

#[tokio::test]
async fn failed_receipt_and_claimed_suspended_child_cancel_after_reopen() {
    assert_orphan_cancelled_after_reopen(SessionStatus::Suspended).await;
}

async fn assert_orphan_cancelled_after_reopen(orphan_status: SessionStatus) {
    use noko_session::{FailureKind, LocalFanoutReceipt, LocalFanoutStatus, NestedInvocationStore};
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
        fail_child: true,
        policy: Some(noko_workflow::fanout::FanoutFailurePolicy::FailFast),
        ..Driver::default()
    };
    let clock = Arc::new(FakeClock::new(now));
    let running_id;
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
                    &Interrupt(&claim, 2)
                )
                .await
                .is_err()
        );
        let parent = SessionStore::load(&store, &id).unwrap();
        let wave = claim
            .load_local_fanout(&parent, &parent.executions[0].execution_id, "g")
            .unwrap();
        for (index, status) in [(0, SessionStatus::Failed), (2, orphan_status)] {
            let branch = &wave.branches[index];
            let initial =
                noko_runner::runner::fanout::local_child_initial(&parent, &wave, branch).unwrap();
            let generation = format!("child-{index}");
            let child = claim
                .admit_local_fanout_child(
                    &parent,
                    &wave,
                    &branch.reservation.key,
                    &initial,
                    &generation,
                )
                .unwrap();
            let child_claim = claim
                .bind_local_fanout_child(
                    &parent,
                    &wave,
                    &branch.reservation.key,
                    &child,
                    &generation,
                )
                .unwrap();
            let mut next = child.clone();
            next.status = status;
            if status == SessionStatus::Failed {
                next.failure_kind = Some(FailureKind::AdapterFailure);
            }
            if status != SessionStatus::Created {
                child_claim.save_claimed(&child, &next).unwrap();
            }
            if status == SessionStatus::Failed {
                claim
                    .settle_local_fanout(
                        &parent,
                        &wave,
                        &branch.reservation.key,
                        &LocalFanoutReceipt {
                            status: LocalFanoutStatus::Failed,
                            output: None,
                            failure_kind: Some(FailureKind::AdapterFailure),
                            blocked_by: vec![],
                        },
                    )
                    .unwrap();
            }
        }
        running_id = wave.branches[2].reservation.child_session_id.clone();
        assert_eq!(
            SessionStore::load(&store, &running_id).unwrap().status,
            orphan_status
        );
    }
    let store = SqliteStore::from_database(schema::open(&path).unwrap());
    let parent = SessionStore::load(&store, &id).unwrap();
    store
        .immediate_transaction(|tx| attempt_proof::fence_claims_in(tx, &id))
        .unwrap();
    attempt_proof::claim(&store, &parent, "owner", "demo", Some(&json!({})), "gen2").unwrap();
    let claim = ClaimedStore::bind(&store, &parent, "owner", "gen2").unwrap();
    let runtime = SequentialRun {
        store: &store,
        clock,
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
    assert_eq!(result.status, SessionStatus::Failed);
    assert_eq!(
        SessionStore::load(&store, &running_id).unwrap().status,
        SessionStatus::Cancelled
    );
    let entries = store.list_by_parent(&id).unwrap();
    let running = entries
        .iter()
        .find(|entry| entry.reservation.child_session_id == running_id)
        .unwrap();
    assert!(running.terminal_receipt_digest.is_some());
    let join = result
        .messages
        .iter()
        .find_map(|m| m.payload.get("fanoutJoin"))
        .unwrap();
    assert!(
        join["branches"]
            .as_array()
            .unwrap()
            .iter()
            .any(|branch| branch["branchId"] == "c" && branch["status"] == "cancelled")
    );
}
