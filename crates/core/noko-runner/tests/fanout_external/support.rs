use noko_clock::FakeClock;
use noko_runner::{
    preflight::{PreflightRequest, ValidatedRun},
    runner::{
        WorkflowRunner,
        execution::{
            FanoutPublication, PublishedStepRoute, SequentialRun, StagedStepOutput,
            StepExecutionDriver, StepFailure, StepPublication,
        },
        fanout::external::{
            CalleeDefinition, CalleeRequest, CalleeResolutionError, ExternalCalleeResolver,
            WithExternalCallees,
        },
    },
};
use noko_session::{ExecutionId, SessionId, SessionSnapshot, SessionStatus, StepExecution};
use noko_store_sqlite::{
    SqliteStore,
    attempt_proof::{self, ClaimedStore},
    schema,
};
use noko_workflow::{
    fanout::{FanoutDeclaration, FanoutFailurePolicy},
    model::{StepId, WorkflowDefinition, WorkflowId},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidationContext},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    future::Future,
    os::unix::fs::PermissionsExt,
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use tokio_util::sync::CancellationToken;

pub fn definition(value: Value) -> WorkflowDefinition {
    WorkflowDefinition::materialize(serde_json::from_value(value).unwrap()).unwrap()
}
pub fn worker() -> WorkflowDefinition {
    definition(
        json!({"id":"worker","nodes":[{"id":"w1","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}},{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}],"transitions":[{"fromStepId":"w1","target":{"kind":"local","toStepId":"w2"}}]}),
    )
}
pub fn parent(
    policy: FanoutFailurePolicy,
    concurrency: u64,
    dependencies: bool,
) -> WorkflowDefinition {
    let mut decl = json!({"groupId":"g","itemsFrom":"/items","failurePolicy":policy,"concurrency":concurrency});
    if dependencies {
        decl["dependencies"] = json!({"branchIdFrom":"/id","dependsOnFrom":"/deps"});
    }
    definition(
        json!({"id":"parent","nodes":[{"id":"src","kind":"agent"},{"id":"join","kind":"agent"}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"join","externalWorkflowId":"worker","fanoutDecl":decl}}]}),
    )
}
#[derive(Default)]
pub struct Driver {
    pub calls: AtomicUsize,
    pub in_flight: AtomicUsize,
    pub max_in_flight: AtomicUsize,
    pub delay_ms: AtomicUsize,
    pub calls_by_step: Mutex<BTreeMap<(String, String), usize>>,
    pub items: Vec<Value>,
    pub nested_targets: Mutex<BTreeMap<String, String>>,
    pub fail: bool,
    pub policy: Option<FanoutFailurePolicy>,
    pub concurrency: u64,
    pub dependencies: bool,
}
impl StepExecutionDriver for Driver {
    fn supports_step_timeout(&self, _: &ValidatedStep) -> bool {
        true
    }
    fn history_input(&self, _: &ValidatedStep, _: &SessionSnapshot) -> Option<Value> {
        Some(json!({"_rielaInput": {"communicationIds": []}}))
    }
    fn max_fanout_concurrency(&self) -> usize {
        2
    }
    fn execute_and_validate<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            let output = match step.step.id.as_str() {
                "src" => json!({"items":self.items}),
                "w1" | "w2" => {
                    struct Active<'a>(&'a AtomicUsize);
                    impl Drop for Active<'_> {
                        fn drop(&mut self) {
                            self.0.fetch_sub(1, Ordering::SeqCst);
                        }
                    }
                    let active = self.in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                    let _guard = Active(&self.in_flight);
                    self.max_in_flight.fetch_max(active, Ordering::SeqCst);
                    let delay = self.delay_ms.load(Ordering::SeqCst);
                    tokio::time::sleep(std::time::Duration::from_millis(if delay == 0 {
                        10
                    } else {
                        delay as u64
                    }))
                    .await;
                    let item = &snapshot.variables["fanout"]["item"];
                    *self
                        .calls_by_step
                        .lock()
                        .unwrap()
                        .entry((item.to_string(), step.step.id.as_str().to_owned()))
                        .or_default() += 1;
                    if self.fail && step.step.id.as_str() == "w1" && item["id"] == "a" {
                        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
                        return Err(StepFailure::from("failure".to_owned()));
                    }
                    if self.fail && item["id"] == "b" {
                        cancel.cancelled().await;
                        return Err(StepFailure::from("cancelled".to_owned()));
                    }
                    if step.step.id.as_str() == "w2" {
                        json!({"item": item, "step": "w2"})
                    } else {
                        item.clone()
                    }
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
        snapshot: &SessionSnapshot,
        _: &StepExecution,
    ) -> Result<StepPublication, String> {
        let id = step.step.id.as_str();
        let nested = self
            .nested_targets
            .lock()
            .unwrap()
            .get(snapshot.workflow_id.as_str())
            .cloned();
        Ok(StepPublication {
            route: PublishedStepRoute {
                next_step_id: match id {
                    "src" => Some("join"),
                    "w1" => Some("w2"),
                    _ => None,
                }
                .map(|v| StepId::new(v).unwrap()),
                transition_label: None,
            },
            deliver_accepted_output: id == "w1",
            accepted_review: None,
            fanout: (id == "w1" && nested.is_some())
                .then(|| FanoutPublication {
                    declaration: FanoutDeclaration {
                        group_id: Some("nested".into()),
                        items_from: Some("/items".into()),
                        concurrency: Some(1),
                        ..Default::default()
                    },
                    target_step_id: StepId::new("w1").unwrap(),
                    external: nested.map(|id| WorkflowId::new(id).unwrap()),
                    read_only: true,
                    cross_workflow: false,
                })
                .or_else(|| {
                    (id == "src").then(|| FanoutPublication {
                        declaration: FanoutDeclaration {
                            group_id: Some("g".into()),
                            items_from: Some("/items".into()),
                            failure_policy: self.policy,
                            concurrency: Some(self.concurrency),
                            dependencies: self.dependencies.then(|| {
                                serde_json::from_value(
                                    json!({"branchIdFrom":"/id","dependsOnFrom":"/deps"}),
                                )
                                .unwrap()
                            }),
                            ..Default::default()
                        },
                        target_step_id: StepId::new("w1").unwrap(),
                        external: Some(WorkflowId::new("worker").unwrap()),
                        read_only: true,
                        cross_workflow: false,
                    })
                }),
        })
    }
}
pub struct Resolver {
    pub definitions: Mutex<BTreeMap<String, WorkflowDefinition>>,
    pub authority: Mutex<String>,
    pub resolve_failure: AtomicUsize,
    pub driver_failure: AtomicUsize,
    pub payloads: Mutex<NodePayloads>,
    pub catalog: PluginCatalog,
    pub driver: Arc<Driver>,
}
impl Resolver {
    pub fn new(driver: Arc<Driver>) -> Self {
        Self {
            definitions: Mutex::new(BTreeMap::from([("worker".into(), worker())])),
            authority: Mutex::new("authority".into()),
            resolve_failure: AtomicUsize::new(0),
            driver_failure: AtomicUsize::new(0),
            payloads: Mutex::new(NodePayloads::new()),
            catalog: PluginCatalog::default(),
            driver,
        }
    }
}
impl ExternalCalleeResolver for Resolver {
    fn resolve(&self, r: &CalleeRequest<'_>) -> Result<CalleeDefinition, CalleeResolutionError> {
        match self.resolve_failure.load(Ordering::SeqCst) {
            1 => return Err(CalleeResolutionError::Invalid("temporary".into())),
            2 => return Err(CalleeResolutionError::Unauthorized),
            _ => {}
        }
        Ok(CalleeDefinition {
            definition: self
                .definitions
                .lock()
                .unwrap()
                .get(r.callee_workflow_id.as_str())
                .cloned()
                .ok_or(CalleeResolutionError::Unknown)?,
            payloads: self.payloads.lock().unwrap().clone(),
            authority: self.authority.lock().unwrap().clone(),
        })
    }
    fn validation_context(&self) -> ValidationContext<'_> {
        ValidationContext {
            catalog: &self.catalog,
            actions: &[],
        }
    }
    fn driver(
        &self,
        _: &ValidatedRun,
        _: &NodePayloads,
    ) -> Result<Arc<dyn StepExecutionDriver>, CalleeResolutionError> {
        if self.driver_failure.load(Ordering::SeqCst) != 0 {
            return Err(CalleeResolutionError::Driver("temporary".into()));
        }
        Ok(self.driver.clone())
    }
}
pub struct Harness {
    pub dir: tempfile::TempDir,
    pub definition: WorkflowDefinition,
    pub payloads: NodePayloads,
    pub catalog: PluginCatalog,
    pub initial: SessionSnapshot,
    pub driver: WithExternalCallees<Driver>,
    pub resolver: Arc<Resolver>,
}
impl Harness {
    pub fn new(
        items: Vec<Value>,
        policy: FanoutFailurePolicy,
        concurrency: u64,
        dependencies: bool,
        fail: bool,
    ) -> Self {
        let dir = tempfile::tempdir().unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let definition = parent(policy, concurrency, dependencies);
        let id = SessionId::new("parent-session").unwrap();
        let now = chrono::Utc::now();
        let initial = SessionSnapshot {
            session_id: id.clone(),
            root_session_id: id,
            parent_session_id: None,
            workflow_id: definition.authored().id.clone(),
            status: SessionStatus::Created,
            failure_kind: None,
            current_step_id: Some(StepId::new("src").unwrap()),
            created_at: now,
            updated_at: now,
            executions: vec![],
            messages: vec![],
            variables: json!({"parentOnly":"secret"}),
            recovery_lineage: None,
            metadata: json!({}),
        };
        let resolver = Arc::new(Resolver::new(Arc::new(Driver {
            fail,
            ..Default::default()
        })));
        let driver = WithExternalCallees {
            inner: Driver {
                items,
                policy: Some(policy),
                concurrency,
                dependencies,
                ..Default::default()
            },
            resolver: resolver.clone(),
        };
        Self {
            dir,
            definition,
            payloads: NodePayloads::new(),
            catalog: PluginCatalog::default(),
            initial,
            driver,
            resolver,
        }
    }
    pub fn store(&self) -> SqliteStore {
        SqliteStore::from_database(schema::open(&self.dir.path().canonicalize().unwrap()).unwrap())
    }
    pub fn request(&self, resume: bool) -> PreflightRequest<'_> {
        PreflightRequest {
            definition: self.definition.clone(),
            payloads: &self.payloads,
            fresh: !resume,
            resume,
            rerun: false,
            max_steps: Some(10),
            max_loop_iterations: 0,
            stall_recovery: None,
            supports_live_cross_workflow: false,
        }
    }
    pub async fn fresh(
        &self,
        store: &SqliteStore,
    ) -> Result<SessionSnapshot, noko_runner::runner::execution::SequentialRunError> {
        attempt_proof::create_claimed(store, &self.initial, "owner", "parent", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(store, &self.initial, "owner", "gen1").unwrap();
        let runtime = SequentialRun {
            store,
            clock: Arc::new(noko_clock::SystemClock),
            driver: &self.driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        WorkflowRunner::default()
            .run_sequential_claimed_fresh(
                self.request(false),
                &ValidationContext {
                    catalog: &self.catalog,
                    actions: &[],
                },
                self.initial.clone(),
                &runtime,
                store,
                &claim,
            )
            .await
    }
}

use noko_session::{ClaimedSessionStore, StoreError};
enum InterruptStore<'a> {
    Borrowed(&'a dyn ClaimedSessionStore),
    Owned(Box<dyn ClaimedSessionStore + 'a>),
}
impl InterruptStore<'_> {
    fn get(&self) -> &dyn ClaimedSessionStore {
        match self {
            Self::Borrowed(store) => *store,
            Self::Owned(store) => store.as_ref(),
        }
    }
}
struct Interrupt<'a>(InterruptStore<'a>, pub u8, pub CancellationToken);
impl ClaimedSessionStore for Interrupt<'_> {
    fn verify_local_fanout_wave(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        if self.1 == 2 {
            return Err(StoreError::Backend("interrupt before admission".into()));
        }
        self.0.get().verify_local_fanout_wave(a, w)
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
        self.0.get().read_local_fanout_receipts(a, w)
    }
    fn skip_local_fanout_branch(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        self.0.get().skip_local_fanout_branch(a, w, k, r)
    }
    fn fence_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        reason: &str,
    ) -> Result<(), StoreError> {
        self.0.get().fence_local_fanout(a, w, reason)
    }
    fn hold_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.get().hold_local_fanout(a, w)
    }

    fn save_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.get().save_claimed(a, b)
    }
    fn release_claimed(&self, a: &SessionSnapshot, b: &SessionSnapshot) -> Result<(), StoreError> {
        self.0.get().release_claimed(a, b)
    }
    fn transfer_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
    ) -> Result<(), StoreError> {
        self.0.get().transfer_claimed(a, b, e)
    }
    fn settle_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
    ) -> Result<(), StoreError> {
        self.0.get().settle_claimed(a, b, e, r)
    }
    fn publish_claimed(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        e: &ExecutionId,
        r: bool,
        v: Option<&noko_session::AcceptedReviewReceipt>,
    ) -> Result<(), StoreError> {
        self.0.get().publish_claimed(a, b, e, r, v)
    }
    fn pin_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        if self.1 == 3 {
            return Err(StoreError::Backend("interrupt before pin".into()));
        }
        self.0.get().pin_local_fanout(a, w)
    }
    fn load_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.get().load_local_fanout(a, e, g)
    }
    fn recover_local_fanout(
        &self,
        a: &SessionSnapshot,
        e: &ExecutionId,
        g: &str,
    ) -> Result<noko_session::LocalFanoutWave, StoreError> {
        self.0.get().recover_local_fanout(a, e, g)
    }
    fn reserve_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        let result = self.0.get().reserve_local_fanout(a, w, k);
        if self.1 == 5 && result.is_ok() {
            self.2.cancel();
        }
        result
    }
    fn admit_local_fanout_child(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<SessionSnapshot, StoreError> {
        self.0.get().admit_local_fanout_child(a, w, k, c, g)
    }
    fn bind_local_fanout_child<'s>(
        &'s self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        c: &SessionSnapshot,
        g: &str,
    ) -> Result<Box<dyn ClaimedSessionStore + 's>, StoreError> {
        let child = self.0.get().bind_local_fanout_child(a, w, k, c, g)?;
        if self.1 == 4 {
            Ok(Box::new(Interrupt(
                InterruptStore::Owned(child),
                5,
                self.2.clone(),
            )))
        } else {
            Ok(child)
        }
    }
    fn settle_local_fanout(
        &self,
        a: &SessionSnapshot,
        w: &noko_session::LocalFanoutWave,
        k: &noko_session::InvocationKey,
        r: &noko_session::LocalFanoutReceipt,
    ) -> Result<noko_session::NestedInvocation, StoreError> {
        let result = self.0.get().settle_local_fanout(a, w, k, r);
        if result.is_ok() && (self.1 == 1 || self.1 == 5) {
            self.2.cancel();
        }
        result
    }
    fn publish_local_fanout(
        &self,
        a: &SessionSnapshot,
        b: &SessionSnapshot,
        wave: &noko_session::LocalFanoutWave,
    ) -> Result<(), StoreError> {
        self.0.get().publish_local_fanout(a, b, wave)
    }
}
impl Harness {
    pub async fn interrupted(&self, store: &SqliteStore) {
        self.interrupted_at(store, false).await;
    }
    pub async fn interrupted_at(&self, store: &SqliteStore, nested: bool) {
        attempt_proof::create_claimed(store, &self.initial, "owner", "parent", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(store, &self.initial, "owner", "gen1").unwrap();
        let cancel = CancellationToken::new();
        let settled = CancellationToken::new();
        let runtime = SequentialRun {
            store,
            clock: Arc::new(FakeClock::new(self.initial.created_at)),
            driver: &self.driver,
            observers: &[],
            cancel: cancel.clone(),
            default_step_timeout_ms: None,
        };
        let runner = WorkflowRunner::default();
        let context = ValidationContext {
            catalog: &self.catalog,
            actions: &[],
        };
        let interrupt = Interrupt(
            InterruptStore::Borrowed(&claim),
            if nested { 4 } else { 1 },
            settled.clone(),
        );
        let mut future = Box::pin(runner.run_sequential_claimed_fresh(
            self.request(false),
            &context,
            self.initial.clone(),
            &runtime,
            store,
            &interrupt,
        ));
        tokio::select! {
            biased;
            () = settled.cancelled() => { cancel.cancel(); },
            result = &mut future => panic!("run returned before cancellation: {result:?}"),
        }
        drop(future);
    }
    pub async fn resume(
        &self,
        store: &SqliteStore,
        generation: &str,
    ) -> Result<SessionSnapshot, noko_runner::runner::execution::SequentialRunError> {
        let parent = noko_session::SessionStore::load(store, &self.initial.session_id).unwrap();
        if parent.status == SessionStatus::Completed {
            let runtime = SequentialRun {
                store,
                clock: Arc::new(FakeClock::new(self.initial.created_at)),
                driver: &self.driver,
                observers: &[],
                cancel: CancellationToken::new(),
                default_step_timeout_ms: None,
            };
            return WorkflowRunner::default()
                .run_sequential(
                    self.request(true),
                    &ValidationContext {
                        catalog: &self.catalog,
                        actions: &[],
                    },
                    self.initial.session_id.clone(),
                    &runtime,
                )
                .await;
        }
        store
            .immediate_transaction(|tx| {
                attempt_proof::fence_claims_in(tx, &self.initial.session_id)
            })
            .unwrap();
        attempt_proof::claim(
            store,
            &parent,
            "owner",
            "parent",
            Some(&json!({})),
            generation,
        )
        .unwrap();
        let claim = ClaimedStore::bind(store, &parent, "owner", generation).unwrap();
        let runtime = SequentialRun {
            store,
            clock: Arc::new(FakeClock::new(self.initial.created_at)),
            driver: &self.driver,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        WorkflowRunner::default()
            .run_sequential_claimed(
                self.request(true),
                &ValidationContext {
                    catalog: &self.catalog,
                    actions: &[],
                },
                self.initial.session_id.clone(),
                &runtime,
                store,
                &claim,
            )
            .await
    }
}
impl Harness {
    pub async fn fresh_without_resolver(
        &self,
        store: &SqliteStore,
    ) -> Result<SessionSnapshot, noko_runner::runner::execution::SequentialRunError> {
        attempt_proof::create_claimed(store, &self.initial, "owner", "parent", &json!({}), "gen1")
            .unwrap();
        let claim = ClaimedStore::bind(store, &self.initial, "owner", "gen1").unwrap();
        let runtime = SequentialRun {
            store,
            clock: Arc::new(FakeClock::new(self.initial.created_at)),
            driver: &self.driver.inner,
            observers: &[],
            cancel: CancellationToken::new(),
            default_step_timeout_ms: None,
        };
        WorkflowRunner::default()
            .run_sequential_claimed_fresh(
                self.request(false),
                &ValidationContext {
                    catalog: &self.catalog,
                    actions: &[],
                },
                self.initial.clone(),
                &runtime,
                store,
                &claim,
            )
            .await
    }
}
