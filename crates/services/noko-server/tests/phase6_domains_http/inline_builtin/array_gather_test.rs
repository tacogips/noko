use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use noko_graphql::{
    Scope,
    execution::{ExecutionMutation, ExecutionPrincipal, ExecutionQuery, SqliteExecutionProvider},
};
use noko_runner::runner::dispatch::MonitoredOutput;
use noko_session::{NestedInvocationStore, SessionStore};
use noko_sqlitex::turso::params;
use std::sync::{
    Mutex,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};

struct WrongExecutor;
impl noko_session::PluginExecutor for WrongExecutor {
    fn execute<'a>(
        &'a self,
        _: &'a noko_workflow::plugin::AuthorizedPluginTarget,
        _: &'a noko_session::PluginExecutionRequest,
    ) -> noko_session::AdapterFuture<'a, noko_session::NodeOutcome> {
        Box::pin(async { Err(noko_session::AdapterError("unexpected execution".into())) })
    }
}

#[derive(Default)]
struct Branches {
    source: AtomicUsize,
    work: AtomicUsize,
    tail: AtomicUsize,
    interrupt: AtomicBool,
    interrupted_child: Mutex<Option<SessionId>>,
}
impl StepExecutionDriver for Branches {
    fn execute_and_validate<'a>(
        &'a self,
        _: &'a ValidatedStep,
        _: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        unreachable!()
    }
    fn execute_with_publication<'a>(
        &'a self,
        step: &'a ValidatedStep,
        snapshot: &'a SessionSnapshot,
        _: &'a ExecutionId,
        _: CancellationToken,
        output: &'a dyn MonitoredOutput,
    ) -> Pin<Box<dyn Future<Output = Result<StagedStepOutput, StepFailure>> + Send + 'a>> {
        Box::pin(async move {
            let value = match step.step.id.as_str() {
                "src" => {
                    self.source.fetch_add(1, Ordering::SeqCst);
                    noko_adapter::workflow_plugin::data::batch(
                        json!({"items":[{"id":"a"},{"id":"b"}],"uniqueBy":"id","bindItems":true})
                            .as_object()
                            .unwrap(),
                    )
                    .unwrap()
                }
                "work" => {
                    self.work.fetch_add(1, Ordering::SeqCst);
                    if self.interrupt.swap(false, Ordering::SeqCst) {
                        *self.interrupted_child.lock().unwrap() = Some(snapshot.session_id.clone());
                        panic!("injected interruption after child admission");
                    }
                    snapshot.variables["fanout"]["item"].clone()
                }
                "tail" => {
                    self.tail.fetch_add(1, Ordering::SeqCst);
                    json!({"tail": true})
                }
                _ => unreachable!(),
            };
            output.validate_in_session(step, snapshot, value)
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

#[tokio::test]
async fn graphql_catalog_gather_publishes_authenticated_local_join() {
    run_catalog_gather(true, false, true, false, false).await;
}

#[tokio::test]
async fn graphql_catalog_gather_without_grant_does_not_claim() {
    run_catalog_gather(false, false, true, false, false).await;
}

#[tokio::test]
async fn graphql_catalog_gather_reopens_settled_child() {
    run_catalog_gather(true, true, true, false, false).await;
}

#[tokio::test]
async fn graphql_catalog_gather_denies_uncertain_child_stop() {
    run_catalog_gather(true, true, false, false, false).await;
}

#[tokio::test]
async fn graphql_catalog_rejects_unsupported_fanout_before_source_step() {
    run_catalog_gather(true, false, true, true, false).await;
}

/// A call-free run with a granted gather stops after the gather step completes
/// and before the step that follows it; the resume runs only that step.
#[tokio::test]
async fn a_granted_gather_run_resumes_after_the_gather_step_completed() {
    run_catalog_gather(true, false, true, false, true).await;
}

/// The same run with an ungranted gather is not launched: nothing could claim
/// the gather step, so the run could not resume.
#[tokio::test]
async fn an_ungranted_gather_run_with_a_tail_step_is_not_launched() {
    run_catalog_gather(false, false, true, false, true).await;
}

async fn run_catalog_gather(
    granted: bool,
    interrupted: bool,
    trusted_stop: bool,
    unsupported: bool,
    tail: bool,
) {
    let artifact_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/d20-array-gather-catalog-e2e");
    std::fs::create_dir_all(&artifact_root).unwrap();
    let temp = tempfile::tempdir_in(artifact_root).unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("temporary-workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    let mut definition = json!({"id":"fixture","nodes":[{"id":"src","kind":"agent"},{"id":"work","kind":"agent"},{"id":"join","kind":"plugin","pluginId":"noko/array-gather","config":{"groupId":"g"}}],"transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"work","joinStepId":"join","fanoutDecl":{"groupId":"g","itemsFrom":"/items","contextFrom":"/receipt"}}},{"fromStepId":"work","target":{"kind":"local","toStepId":"join"}}]});
    if tail {
        definition["nodes"]
            .as_array_mut()
            .unwrap()
            .push(json!({"id":"tail","kind":"agent"}));
        definition["transitions"]
            .as_array_mut()
            .unwrap()
            .push(json!({"fromStepId":"join","target":{"kind":"local","toStepId":"tail"}}));
    }
    if unsupported {
        definition["transitions"][0]["target"]["fanoutDecl"]["writeOwnership"] =
            json!({"mode":"isolated-workspace"});
    }
    std::fs::write(
        dir.join("workflow.json"),
        serde_json::to_vec(&definition).unwrap(),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("project")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/locks")).unwrap();
    std::fs::create_dir_all(root.join("temporary-workflows/.registry-state/transactions")).unwrap();
    std::fs::set_permissions(
        root.join("temporary-workflows/.registry-state"),
        std::fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    std::fs::create_dir_all(root.join("temporary")).unwrap();
    let catalog = Arc::new(Catalog::new(
        root.join("project"),
        root.clone(),
        MutableRegistry::new(root.join("temporary-workflows"), root.join("temporary")),
    ));
    let origin = catalog
        .resolve(&noko_registry::catalog::WorkflowQuery {
            scope: noko_registry::catalog::WorkflowScope::User,
            name: "fixture".into(),
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap()
        .candidate
        .origin_id;
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let wid = WorkflowId::new("fixture").unwrap();
    let branches = Arc::new(Branches::default());
    branches.interrupt.store(interrupted, Ordering::SeqCst);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("fixture".into(), (origin.clone(), wid.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/array-gather").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: branches.clone(),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: None,
            inputs: BTreeMap::new(),
        },
    });
    let builtins = BuiltinPorts {
        root: root.clone(),
        grants: [(
            (origin.clone(), wid.clone()),
            WorkflowGrants {
                caller_ceiling: if granted {
                    ScopeSet::new(["noko/array-gather"]).unwrap()
                } else {
                    ScopeSet::default()
                },
                ..WorkflowGrants::default()
            },
        )]
        .into(),
        command: None,
        data_config: Arc::new(Ports),
        store: store.clone(),
        clock: clock.clone(),
        fetcher: NoNetwork,
        browser: NoBrowser,
        discovery_providers: vec![],
        sdk_transport: Arc::new(noko_ai_agents::driver::httpturn::HttpxTransport::new()),
        sdk_allow_loopback_http: false,
        discovery_credentials: None,
        web_timeout_ceiling: Duration::from_secs(1),
        stores: vec![],
        admission: Arc::new(|| {
            Ok(
                PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None)
                    .unwrap(),
            )
        }),
        launch: Arc::new({
            let root = root.clone();
            move || PluginLaunchHost {
                app_root: root.clone(),
                owner_home: root.clone(),
                worker_executable: root.join("unused"),
                api_url: None,
                build_runtime_parent: None,
                build_tools: BTreeMap::new(),
            }
        }),
        bindings: Arc::new(Vec::new),
        commands: Arc::new(Ports),
        registry: PluginInvocationRegistry::new(),
        timeout: Duration::from_secs(1),
    };
    let composed = noko_server::builtin_execution::catalog_execution_factory(
        factory,
        Arc::new(noko_server::builtin_execution::ServerNativeHost::new(
            BTreeMap::new(),
        )),
        builtins,
    )
    .unwrap();
    if granted && !unsupported {
        let trusted = composed.resolve("fixture", None).unwrap();
        let workflow = noko_workflow::validate::DefaultValidator
            .validate_with_payloads(
                trusted.definition,
                &trusted.payloads,
                &noko_workflow::validate::ValidationContext {
                    catalog: &trusted.catalog,
                    actions: &trusted.actions,
                },
            )
            .unwrap();
        let mut driver = composed
            .driver_for_owner(
                &workflow,
                &trusted.payloads,
                &noko_adapter::workflow_plugin::AuthenticatedOwner::for_test("owner"),
            )
            .unwrap();
        assert!(composed.gather_route_witness(&driver).is_some());
        let original = driver.plugin_executor.take();
        driver.plugin_executor = Some(Arc::new(WrongExecutor));
        assert!(composed.gather_route_witness(&driver).is_none());
        driver.plugin_executor = original;
        let changed = Arc::make_mut(&mut driver.workflow);
        let mut pin = changed.definition.source_pin().unwrap().clone();
        pin.definition_revision.push('0');
        changed.definition = changed.definition.clone().with_source_pin(pin);
        assert!(composed.gather_route_witness(&driver).is_none());
    }
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(noko_graphql::execution::SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), composed.clone(), clock.clone())
            .with_local_routes()
            .with_execution_locks(locks.clone())
            .with_direct_driver(
                noko_graphql::execution::DirectDriverRegistration::new(
                    "fixture-branches-v1".into(),
                    branches.clone(),
                )
                .unwrap(),
            ),
    );
    let schema = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    if tail && granted {
        // The step after the gather cannot be admitted: the run stops with the
        // gather step complete and nothing of the tail step run.
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute_batch(
                        "CREATE TRIGGER synthetic_crash BEFORE INSERT ON workflow_attempt_proofs \
                         WHEN NOT EXISTS(SELECT 1 FROM workflow_local_fanout_child_claims WHERE child_session_id=NEW.session_id) \
                         AND (SELECT COUNT(*) FROM workflow_attempt_proofs WHERE session_id=NEW.session_id)>=2 \
                         BEGIN SELECT RAISE(ABORT, 'synthetic crash'); END;",
                    )
                    .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
            })
            .unwrap();
        let response = schema
            .execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"fixture\", maxSteps: 6}) { sessionId status } }").data(principal.clone()))
            .await;
        assert!(
            !response.errors.is_empty(),
            "the synthetic crash must stop the run"
        );
        store
            .immediate_transaction(|tx| {
                tx.connection()
                    .execute_batch("DROP TRIGGER synthetic_crash;")
                    .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
            })
            .unwrap();
        let (id, before): (SessionId, SessionSnapshot) = {
            let ids: Vec<String> = store
                .immediate_transaction(|tx| {
                    let mut statement = tx
                        .connection()
                        .prepare("SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id IS NULL")
                        .map_err(|error| noko_session::StoreError::Backend(error.to_string()))?;
                    statement
                        .query_map([], |row| row.get(0))
                        .and_then(Iterator::collect)
                        .map_err(|error| noko_session::StoreError::Backend(error.to_string()))
                })
                .unwrap();
            assert_eq!(ids.len(), 1);
            let id = SessionId::new(ids[0].clone()).unwrap();
            let snapshot = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
            (id, snapshot)
        };
        assert_eq!(before.status, noko_session::SessionStatus::Running);
        let steps: Vec<_> = before
            .executions
            .iter()
            .map(|e| e.step_id.to_string())
            .collect();
        assert_eq!(steps, ["src", "join"], "the gather step is complete");
        assert_eq!(branches.tail.load(Ordering::SeqCst), 0);
        drop(schema);
        drop(provider);
        let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let provider = Arc::new(
            SqliteExecutionProvider::new(reopened.clone(), composed, clock)
                .with_local_routes()
                .with_execution_locks(locks)
                .with_direct_driver(
                    noko_graphql::execution::DirectDriverRegistration::new(
                        "fixture-branches-v1".into(),
                        branches.clone(),
                    )
                    .unwrap(),
                ),
        );
        let schema = Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider),
            EmptySubscription,
        )
        .finish();
        let query = format!(
            "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
            id.as_str()
        );
        let response = schema.execute(Request::new(query).data(principal)).await;
        assert!(response.errors.is_empty(), "{:?}", response.errors);
        let after = reopened
            .load_owned_snapshot(&id, "owner")
            .unwrap()
            .unwrap()
            .1;
        assert_eq!(after.status, noko_session::SessionStatus::Completed);
        let steps: Vec<_> = after
            .executions
            .iter()
            .map(|e| e.step_id.to_string())
            .collect();
        assert_eq!(steps, ["src", "join", "tail"]);
        // The completed steps did not run again.
        assert_eq!(after.executions[..2], before.executions[..]);
        assert_eq!(branches.source.load(Ordering::SeqCst), 1);
        assert_eq!(branches.work.load(Ordering::SeqCst), 2);
        assert_eq!(branches.tail.load(Ordering::SeqCst), 1);
        return;
    }
    let response = schema.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"fixture\", maxSteps: 5}) { sessionId status } }").data(principal)).await;
    if unsupported {
        assert!(
            !response.errors.is_empty(),
            "unsupported fanout must fail admission"
        );
        assert_eq!(branches.source.load(Ordering::SeqCst), 0);
        assert_eq!(branches.work.load(Ordering::SeqCst), 0);
        store
            .immediate_transaction(|tx| {
                for table in [
                    "workflow_runtime_snapshots",
                    "workflow_runtime_executions",
                    "workflow_session_claims",
                    "workflow_local_fanout_waves",
                    "workflow_fanout_joins",
                    "workflow_execution_admissions",
                ] {
                    let count: i64 = tx
                        .connection()
                        .query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |row| {
                            row.get(0)
                        })
                        .unwrap();
                    assert_eq!(count, 0, "unexpected row in {table}");
                }
                Ok(())
            })
            .unwrap();
        return;
    }
    if !granted {
        assert!(!response.errors.is_empty());
        // Refused at launch, naming the step and kind: nothing could claim it.
        let message = &response.errors[0].message;
        assert!(
            message.contains("Step 'join'")
                && message.contains("array-gather add-on without a host grant")
                && message.contains("cannot run under a durable claim"),
            "{message}"
        );
        assert_eq!(branches.work.load(Ordering::SeqCst), 0);
        return;
    }
    if interrupted {
        assert!(
            !response.errors.is_empty(),
            "interruption must abort the run"
        );
        let child_id = branches.interrupted_child.lock().unwrap().clone().unwrap();
        let child = store
            .load_owned_snapshot(&child_id, "owner")
            .unwrap()
            .unwrap()
            .1;
        let parent_id = child.parent_session_id.clone().unwrap();
        let execution = child.executions.last().unwrap().execution_id.clone();
        let generation: String = store.immediate_transaction(|tx| {
            Ok(tx.connection().query_row(
                "SELECT child_generation FROM workflow_local_fanout_child_claims WHERE child_session_id=?1",
                params![child_id.as_str()], |row| row.get(0),
            ).unwrap())
        }).unwrap();
        let mut settled = child.clone();
        let attempt = settled.executions.last_mut().unwrap();
        attempt.status = noko_session::ExecutionStatus::Failed;
        attempt.failure_kind = Some(noko_session::FailureKind::Stalled);
        attempt.failure_reason = Some("stall_recovery:rerun:restart=1".into());
        attempt.completed_at = Some(child.updated_at);
        if trusted_stop {
            noko_store_sqlite::attempt_proof::settle_claimed(
                &store,
                &child,
                &settled,
                "owner",
                &generation,
                &execution,
            )
            .unwrap();
        }
        drop(schema);
        drop(provider);
        let reopened = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
        let provider = Arc::new(
            SqliteExecutionProvider::new(reopened.clone(), composed, clock)
                .with_local_routes()
                .with_execution_locks(locks)
                .with_direct_driver(
                    noko_graphql::execution::DirectDriverRegistration::new(
                        "fixture-branches-v1".into(),
                        branches.clone(),
                    )
                    .unwrap(),
                ),
        );
        let schema = Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider),
            EmptySubscription,
        )
        .finish();
        let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
        let query = format!(
            "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
            parent_id.as_str()
        );
        if !trusted_stop {
            // Resuming the running child session itself is refused for what it
            // is, not as an interrupted git step.
            let direct = format!(
                "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
                child_id.as_str()
            );
            let refused = schema
                .execute(Request::new(direct).data(principal.clone()))
                .await;
            assert!(!refused.errors.is_empty(), "a child resume must be refused");
            assert!(
                !format!("{:?}", refused.errors).contains("interrupted git step"),
                "{:?}",
                refused.errors
            );
        }
        let response = schema.execute(Request::new(query).data(principal)).await;
        if !trusted_stop {
            assert!(
                !response.errors.is_empty(),
                "uncertain worker stop must be denied"
            );
            assert_eq!(
                reopened
                    .load_owned_snapshot(&child_id, "owner")
                    .unwrap()
                    .unwrap()
                    .1,
                child
            );
            assert_eq!(branches.work.load(Ordering::SeqCst), 1);
            return;
        }
        let snapshot = reopened
            .load_owned_snapshot(&parent_id, "owner")
            .unwrap()
            .unwrap()
            .1;
        assert_eq!(
            snapshot
                .executions
                .last()
                .unwrap()
                .accepted_output
                .as_ref()
                .unwrap()["items"],
            json!([{"id":"a"},{"id":"b"}])
        );
        assert_eq!(branches.source.load(Ordering::SeqCst), 1);
        assert_eq!(branches.work.load(Ordering::SeqCst), 3);
        let receipts = reopened.list_by_parent(&parent_id).unwrap();
        assert_eq!(receipts.len(), 2);
        assert!(
            receipts
                .iter()
                .all(|receipt| receipt.terminal_receipt_digest.is_some())
        );
        assert!(
            response.errors.is_empty(),
            "trusted settled child recovery: {:?}",
            response.errors
        );
        let reopened_after_settlement = SqliteStore::from_database(schema::open(&root).unwrap());
        let persisted = reopened_after_settlement
            .load_owned_snapshot(&parent_id, "owner")
            .unwrap()
            .unwrap()
            .1;
        assert!(persisted.recovery_lineage.is_some());
        assert_eq!(persisted, snapshot);
        assert_eq!(
            reopened_after_settlement
                .list_by_parent(&parent_id)
                .unwrap(),
            receipts
        );
        assert_eq!(branches.source.load(Ordering::SeqCst), 1);
        assert_eq!(branches.work.load(Ordering::SeqCst), 3);
        return;
    }
    assert!(response.errors.is_empty(), "{:?}", response.errors);
    let value = response.data.into_json().unwrap();
    assert_eq!(value["executeWorkflow"]["status"], "completed");
    let id = SessionId::new(value["executeWorkflow"]["sessionId"].as_str().unwrap()).unwrap();
    let snapshot = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(
        snapshot
            .executions
            .last()
            .unwrap()
            .accepted_output
            .as_ref()
            .unwrap()["items"],
        json!([{"id":"a"},{"id":"b"}])
    );
    assert_eq!(branches.source.load(Ordering::SeqCst), 1);
    assert_eq!(branches.work.load(Ordering::SeqCst), 2);
    let receipts = store.list_by_parent(&id).unwrap();
    assert_eq!(receipts.len(), 2);
    assert!(receipts.iter().all(|r| r.terminal_receipt_digest.is_some()));
    for receipt in &receipts {
        let child = store
            .load_owned_snapshot(&receipt.reservation.child_session_id, "owner")
            .unwrap()
            .unwrap()
            .1;
        let execution_ids: Vec<_> = child
            .executions
            .iter()
            .map(|execution| execution.execution_id.clone())
            .collect();
        assert!(
            store
                .direct_route_history_matches(
                    &child.session_id,
                    "owner",
                    &execution_ids,
                    "fixture-branches-v1"
                )
                .unwrap()
        );
    }
    drop(store);
    let reopened = SqliteStore::from_database(schema::open(&root).unwrap());
    assert_eq!(reopened.list_by_parent(&id).unwrap(), receipts);
    assert_eq!(
        SessionStore::load(&reopened, &id).unwrap().status,
        noko_session::SessionStatus::Completed
    );
}
