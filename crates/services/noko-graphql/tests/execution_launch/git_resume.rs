use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use noko_graphql::execution::{DirectDriverRegistration, ExecutionMutation, ExecutionQuery};
use noko_retention::exec_lock::SessionExecutionLockRegistry;
use noko_session::{
    GitAttemptRecord, GitDisposition, GitFinalizationReceipt, GitFinalizeOutcome, NodeOutcome,
    PluginAuthoredContext, PluginDispatchContext, PluginExecutionRequest, PluginExecutor,
};
use noko_sqlitex::turso::params;
use noko_workflow::{model::PluginId, plugin::AuthorizedPluginTarget};
use std::sync::atomic::{AtomicUsize, Ordering};

struct FakeGit {
    journal: std::path::PathBuf,
    attempts: Mutex<Vec<GitAttemptRecord>>,
    local_effects: AtomicUsize,
    remote_effects: AtomicUsize,
    unknown: bool,
}
impl PluginExecutor for FakeGit {
    fn execute<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        panic!("ordinary executor")
    }
    fn step_teardown_verified(
        &self,
        _: &noko_workflow::model::WorkflowId,
        _: &AuthorizedPluginTarget,
    ) -> bool {
        true
    }
    fn execute_git_finalization<'a>(
        &'a self,
        _: &'a AuthorizedPluginTarget,
        _: &'a PluginExecutionRequest,
        _: PluginAuthoredContext<'a>,
        context: PluginDispatchContext<'a>,
        record: &'a GitAttemptRecord,
    ) -> AdapterFuture<'a, GitFinalizeOutcome> {
        Box::pin(async move {
            assert_eq!(
                context.execution_identity.unwrap().step_execution_id,
                record.binding.execution_id
            );
            self.attempts.lock().unwrap().push(record.clone());
            if !self.journal.exists() {
                std::fs::write(&self.journal, record.binding.execution_id.as_str()).unwrap();
                self.local_effects.fetch_add(1, Ordering::SeqCst);
                panic!("simulated interruption after durable fake commit");
            }
            assert_eq!(
                std::fs::read_to_string(&self.journal).unwrap(),
                record.binding.execution_id.as_str()
            );
            if self.unknown {
                return Ok(GitFinalizeOutcome {
                    output: json!({}),
                    disposition: GitDisposition::Ambiguous,
                });
            }
            Ok(GitFinalizeOutcome {
                output: json!({"ok":true}),
                disposition: GitDisposition::Committed {
                    receipt: GitFinalizationReceipt {
                        route: record.binding.route,
                        journal_key: "fake-journal".into(),
                        journal_digest: "a".repeat(64),
                        operation_token: "fake-token".into(),
                        candidate: "fake-candidate".into(),
                        branch: "fake-branch".into(),
                        remote_ref: None,
                        already_committed: true,
                        binding_execution_id: Some(record.binding.execution_id.clone()),
                    },
                },
            })
        })
    }
}
struct GitFactory {
    plugin: &'static str,
    git: Arc<FakeGit>,
    clock: Arc<dyn Clock>,
    direct: Arc<dyn noko_runner::runner::execution::StepExecutionDriver>,
}
impl ExecutionFactory for GitFactory {
    fn resolve(&self, _: &str, _: Option<&str>) -> Result<TrustedWorkflow, ExecutionRejection> {
        let definition = serde_json::from_value(json!({
            "id": "fixture",
            "nodes": [{"id": "n", "kind": "plugin", "pluginId": self.plugin}],
            "steps": [{"id": "step", "nodeId": "n"}],
        }))
        .unwrap();
        let definition = WorkflowDefinition::materialize(definition)
            .unwrap()
            .with_source_pin(noko_workflow::model::WorkflowSourcePin {
                origin_id: "fixture".into(),
                mutable_registry_digest: "a".repeat(64),
                definition_revision: "b".repeat(64),
            });
        Ok(TrustedWorkflow {
            name: "trusted".into(),
            definition,
            payloads: NodePayloads::new(),
            catalog: PluginCatalog {
                allowed: [PluginId::new(self.plugin).unwrap()].into(),
            },
            actions: vec![],
            max_loop_iterations: 0,
        })
    }
    fn driver(
        &self,
        workflow: &ValidatedWorkflow,
        _: &NodePayloads,
    ) -> Result<DispatchDriver, ExecutionRejection> {
        Ok(DispatchDriver {
            workflow: Arc::new(workflow.clone()),
            nodes: BTreeMap::from([(
                NodeId::new("n").unwrap(),
                DispatchNode::Plugin {
                    input: json!({}),
                    attachments: vec![],
                },
            )]),
            monitored: self.direct.clone(),
            output: Arc::new(Output(Mutex::new(None))),
            clock: self.clock.clone(),
            plugin_resolver: None,
            plugin_executor: Some(self.git.clone()),
            projector: Arc::new(Projector),
            distributed: None,
        })
    }
}
#[tokio::test]
async fn graphql_commit_interrupted_then_same_root_resume() {
    run_scenario(false).await;
}

#[tokio::test]
async fn graphql_commit_unknown_observation_retains_custody() {
    run_scenario(true).await;
}

/// A git step of another route stopped inside its attempt cannot be adopted:
/// the resume is refused as an interrupted git step, never run again.
#[tokio::test]
async fn graphql_push_interrupted_resume_is_refused_as_a_git_step() {
    let (root, rejection) = interrupted_resume_refusal("noko/git-push").await;
    let message = rejection.expect("the resume must be refused");
    assert!(message.contains("interrupted git step"), "{message}");
    assert!(
        message.contains("INTERRUPTED_STEP_UNKNOWN_EFFECT"),
        "{message}"
    );
    std::fs::remove_dir_all(root).unwrap();
}

async fn run_scenario(unknown: bool) {
    run_scenario_with("noko/git-commit", unknown).await;
}

async fn interrupted_resume_refusal(plugin: &'static str) -> (std::path::PathBuf, Option<String>) {
    let root = std::env::temp_dir().join(format!("noko-git-refusal-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let direct: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(super::resume_fixture_support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
    let git = Arc::new(FakeGit {
        journal: root.join("fake-journal"),
        attempts: Mutex::new(vec![]),
        local_effects: AtomicUsize::new(0),
        remote_effects: AtomicUsize::new(0),
        unknown: false,
    });
    let factory = Arc::new(GitFactory {
        plugin,
        git: git.clone(),
        clock: clock.clone(),
        direct: direct.clone(),
    });
    let build = |store: &Arc<SqliteStore>| {
        let provider = Arc::new(
            SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
                .with_execution_locks(registry.clone())
                .with_direct_driver(
                    DirectDriverRegistration::new("git-fixture-v1".into(), direct.clone()).unwrap(),
                ),
        );
        Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider),
            EmptySubscription,
        )
        .finish()
    };
    let api = build(&store);
    let start = api.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\", maxSteps: 1}) { sessionId status } }").data(principal("owner"))).await;
    assert!(!start.errors.is_empty());
    let id = git.attempts.lock().unwrap()[0].binding.session_id.clone();
    drop(api);
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let api = build(&store);
    let query = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
        id.as_str()
    );
    let resumed = api
        .execute(Request::new(&query).data(principal("owner")))
        .await;
    let message = resumed.errors.first().map(|error| format!("{error:?}"));
    // Nothing ran again.
    assert_eq!(git.local_effects.load(Ordering::SeqCst), 1);
    drop(api);
    drop(store);
    (root, message)
}

async fn run_scenario_with(plugin: &'static str, unknown: bool) {
    let root = std::env::temp_dir().join(format!("noko-git-e2e-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&root).unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let root = root.canonicalize().unwrap();
    let locks = root.join("locks");
    std::fs::create_dir(&locks).unwrap();
    let registry = Arc::new(SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&locks, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let clock: Arc<dyn Clock> = Arc::new(SystemClock);
    let direct: Arc<dyn noko_runner::runner::execution::StepExecutionDriver> =
        Arc::new(super::resume_fixture_support::Driver {
            signal: Mutex::new(None),
            wait: false,
        });
    let git = Arc::new(FakeGit {
        journal: root.join("fake-journal"),
        attempts: Mutex::new(vec![]),
        local_effects: AtomicUsize::new(0),
        remote_effects: AtomicUsize::new(0),
        unknown,
    });
    let factory = Arc::new(GitFactory {
        plugin,
        git: git.clone(),
        clock: clock.clone(),
        direct: direct.clone(),
    });
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory.clone(), clock.clone())
            .with_execution_locks(registry.clone())
            .with_direct_driver(
                DirectDriverRegistration::new("git-fixture-v1".into(), direct.clone()).unwrap(),
            ),
    );
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let start = api.execute(Request::new("mutation { executeWorkflow(input: {workflowName: \"trusted\", maxSteps: 1}) { sessionId status } }").data(principal("owner"))).await;
    assert!(!start.errors.is_empty());
    let record = git.attempts.lock().unwrap()[0].clone();
    let id = record.binding.session_id.clone();
    assert_eq!(git.local_effects.load(Ordering::SeqCst), 1);
    drop(api);
    drop(provider);
    drop(store);
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let provider = Arc::new(
        SqliteExecutionProvider::new(store.clone(), factory, clock)
            .with_execution_locks(registry.clone())
            .with_direct_driver(
                DirectDriverRegistration::new("git-fixture-v1".into(), direct).unwrap(),
            ),
    );
    let api = Schema::build(
        ExecutionQuery(provider.clone()),
        ExecutionMutation(provider.clone()),
        EmptySubscription,
    )
    .finish();
    let query = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
        id.as_str()
    );
    let wrong = api
        .execute(Request::new(&query).data(principal("other")))
        .await;
    assert!(!wrong.errors.is_empty());
    let mut wrong_capability = record.binding.clone();
    wrong_capability.capability_digest = "b".repeat(64);
    assert!(
        store
            .git_attempt_for_reentry(&wrong_capability, "owner")
            .is_err()
    );
    let resumed = api
        .execute(Request::new(&query).data(principal("owner")))
        .await;
    if unknown {
        assert!(!resumed.errors.is_empty());
        let snapshot = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
        assert!(
            noko_store_sqlite::attempt_proof::ClaimedStore::bind(
                &store,
                &snapshot,
                "owner",
                "stale-generation"
            )
            .is_err()
        );
        assert!(
            store
                .git_finalization_receipts(&id, "owner")
                .unwrap()
                .is_empty()
        );
        let again = api
            .execute(Request::new(&query).data(principal("owner")))
            .await;
        assert!(!again.errors.is_empty());
        assert_eq!(git.attempts.lock().unwrap().len(), 2);
        assert_eq!(git.local_effects.load(Ordering::SeqCst), 1);
        assert_eq!(git.remote_effects.load(Ordering::SeqCst), 0);
        drop(api);
        drop(provider);
        drop(store);
        drop(registry);
        std::fs::remove_dir_all(root).unwrap();
        return;
    }
    assert!(resumed.errors.is_empty(), "{:?}", resumed.errors);
    assert_eq!(
        resumed.data.into_json().unwrap()["resumeSession"]["status"],
        "completed"
    );
    let attempts = git.attempts.lock().unwrap();
    assert_eq!(attempts.len(), 2);
    assert_eq!(attempts[0], attempts[1]);
    assert_eq!(git.local_effects.load(Ordering::SeqCst), 1);
    assert_eq!(git.remote_effects.load(Ordering::SeqCst), 0);
    let receipts = store.git_finalization_receipts(&id, "owner").unwrap();
    assert_eq!(receipts.len(), 1);
    assert_eq!(
        receipts[0].binding_execution_id.as_ref(),
        Some(&record.binding.execution_id)
    );
    store
        .immediate_transaction(|tx| {
            let (execution, owner, state): (String, String, String) = tx.connection().query_row(
            "SELECT execution_id, owner, state FROM workflow_git_attempts WHERE session_id = ?1",
            params![id.as_str()], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).unwrap();
            assert_eq!(execution, record.binding.execution_id.as_str());
            assert_eq!(owner, "owner");
            assert_eq!(state, "committed");
            Ok(())
        })
        .unwrap();
    let snapshot = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(snapshot.executions.len(), 1);
    assert_eq!(
        snapshot.executions[0].execution_id,
        record.binding.execution_id
    );
    drop(attempts);
    drop(api);
    drop(provider);
    drop(store);
    drop(registry);
    std::fs::remove_dir_all(root).unwrap();
}
