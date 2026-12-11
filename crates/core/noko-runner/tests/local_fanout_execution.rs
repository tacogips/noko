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
}
impl StepExecutionDriver for Driver {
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
                    json!({"items":["a","b"]})
                }
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    if self.fail_child {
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
// This store intentionally inherits the default fanout admission capability.
struct DefaultClaim;
impl ClaimedSessionStore for DefaultClaim {
    fn save_claimed(&self, _: &SessionSnapshot, _: &SessionSnapshot) -> Result<(), StoreError> {
        unreachable!()
    }
    fn release_claimed(&self, _: &SessionSnapshot, _: &SessionSnapshot) -> Result<(), StoreError> {
        unreachable!()
    }
    fn transfer_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
    ) -> Result<(), StoreError> {
        unreachable!()
    }
    fn settle_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
        _: bool,
    ) -> Result<(), StoreError> {
        unreachable!()
    }
    fn publish_claimed(
        &self,
        _: &SessionSnapshot,
        _: &SessionSnapshot,
        _: &ExecutionId,
        _: bool,
        _: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        unreachable!()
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
async fn two_branches_survive_reopen_after_publication_failure() {
    reopen_scenario(false, false).await;
}

#[tokio::test]
async fn admitted_child_relinks_after_bind_failure() {
    reopen_scenario(true, false).await;
}

#[tokio::test]
async fn failing_child_leaves_parent_staged_with_receipt() {
    reopen_scenario(false, true).await;
}

pub(crate) async fn reopen_scenario(fail_bind: bool, fail_child: bool) {
    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().canonicalize().unwrap();
    let definition=WorkflowDefinition::materialize(serde_json::from_value(json!({"id":"demo","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items"}}}]})).unwrap()).unwrap();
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
        fail_child,
        ..Driver::default()
    };
    let clock = Arc::new(FakeClock::new(now));
    let mut receipts_before = Vec::new();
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
                    &Interrupt(&claim, fail_bind)
                )
                .await
                .is_err()
        );
        if fail_child {
            let staged = store.load(&id).unwrap();
            assert_eq!(staged.status, SessionStatus::Running);
            assert!(staged.messages.is_empty());
            let wave = claim
                .load_local_fanout(&staged, &staged.executions[0].execution_id, "g")
                .unwrap();
            let branch = &wave.branches[0];
            let child = store.load(&branch.reservation.child_session_id).unwrap();
            assert_eq!(child.status, SessionStatus::Failed);
            let invocation = claim
                .reserve_local_fanout(&staged, &wave, &branch.reservation.key)
                .unwrap();
            assert!(invocation.terminal_receipt_digest.is_some());
            return;
        }
        assert_eq!(
            driver.work.load(Ordering::SeqCst),
            if fail_bind { 0 } else { 2 }
        );
        let staged = store.load(&id).unwrap();
        let wave = claim
            .load_local_fanout(&staged, &staged.executions[0].execution_id, "g")
            .unwrap();
        assert_eq!(wave.branches.len(), 2);
        if !fail_bind {
            receipts_before = noko_session::NestedInvocationStore::list_by_parent(&store, &id)
                .unwrap()
                .into_iter()
                .map(|entry| entry.terminal_receipt_digest.unwrap())
                .collect();
            assert_eq!(receipts_before.len(), 2);
        }
        if fail_bind {
            let child = store
                .load(&wave.branches[0].reservation.child_session_id)
                .unwrap();
            assert_eq!(child.status, SessionStatus::Created);
            assert!(
                matches!(DefaultClaim.bind_local_fanout_child(&staged, &wave, &wave.branches[0].reservation.key, &child, "generation"), Err(StoreError::Backend(message)) if message == "local fanout child admission unsupported")
            );
        } else {
            for (index, branch) in wave.branches.iter().enumerate() {
                let child = store.load(&branch.reservation.child_session_id).unwrap();
                assert_eq!(child.status, SessionStatus::Completed);
                assert_eq!(child.parent_session_id.as_ref(), Some(&id));
                assert_eq!(child.current_step_id.as_ref(), Some(&wave.join));
                assert_eq!(
                    child
                        .executions
                        .last()
                        .unwrap()
                        .completes_root_without_output(),
                    Some(true)
                );
                assert_eq!(child.messages.len(), 1);
                assert_eq!(child.messages[0].payload, json!(["a", "b"][index]));
            }
        }
    }
    {
        let store = SqliteStore::from_database(schema::open(&path).unwrap());
        let staged = store.load(&id).unwrap();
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
        if !fail_bind {
            let receipts_after: Vec<_> =
                noko_session::NestedInvocationStore::list_by_parent(&store, &id)
                    .unwrap()
                    .into_iter()
                    .map(|entry| entry.terminal_receipt_digest.unwrap())
                    .collect();
            assert_eq!(receipts_before, receipts_after);
        }
        assert_eq!(result.status, SessionStatus::Completed);
        assert_eq!(result.messages.len(), 1);
        let source = &result.executions[0].execution_id;
        let destination = StepId::new("join").unwrap();
        assert_eq!(
            store
                .read_local_fanout_join(&result.workflow_id, &id, source, "g", &destination)
                .unwrap(),
            result.messages[0].payload.get("fanoutJoin").cloned()
        );
        assert!(
            store
                .read_local_fanout_join(&result.workflow_id, &id, source, "other", &destination)
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .read_local_fanout_join(
                    &result.workflow_id,
                    &id,
                    source,
                    "g",
                    &StepId::new("work").unwrap()
                )
                .is_err()
        );
        assert_eq!(driver.source.load(Ordering::SeqCst), 1);
        assert_eq!(driver.work.load(Ordering::SeqCst), 2);
        assert_eq!(driver.join.load(Ordering::SeqCst), 1);
    }
}
