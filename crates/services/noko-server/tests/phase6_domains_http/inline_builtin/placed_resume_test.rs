//! A call-free run with placed steps launches claimed, so that it resumes after
//! the process is killed inside a placed step: the interrupted placed step has
//! an unknown remote effect, so an unacknowledged resume refuses it and an
//! acknowledged resume runs it again.
use super::*;
use async_graphql::{EmptySubscription, Request, Schema};
use noko_graphql::{
    Scope,
    execution::{ExecutionMutation, ExecutionPrincipal, ExecutionQuery, SqliteExecutionProvider},
};
use noko_session::SessionStore;
use noko_sqlitex::turso::params;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

/// The remote executor: the second placed call never returns once armed.
#[derive(Default)]
struct KilledRemote {
    calls: AtomicUsize,
    kill_second: AtomicBool,
}
impl DistributedNodeExecutor for KilledRemote {
    fn execute(
        &self,
        _: NodeRequest,
        _: Option<chrono::DateTime<chrono::Utc>>,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<JobResult, PlacedExecutionError>> + Send + '_>> {
        let call = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
        let kill = call == 2 && self.kill_second.swap(false, Ordering::SeqCst);
        Box::pin(async move {
            if kill {
                // The process is killed while this step is running.
                std::future::pending::<()>().await;
            }
            Ok(JobResult {
                outcome: JobOutcome::Succeeded,
                output: json!({"remote": call}),
                artifacts: vec![],
                error: None,
            })
        })
    }
}

struct RemoveEmptyDir(std::path::PathBuf);
impl Drop for RemoveEmptyDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir(&self.0);
    }
}

#[tokio::test]
async fn a_placed_run_launches_claimed_and_resumes_only_when_acknowledged() {
    let artifact_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../target/p11-placed-resume-e2e");
    std::fs::create_dir_all(&artifact_root).unwrap();
    // Declared before `temp` so it drops after it: removes the (then empty)
    // fixture parent so the test leaves nothing behind under target/.
    let _parent_cleanup = RemoveEmptyDir(artifact_root.clone());
    let temp = tempfile::tempdir_in(&artifact_root).unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
    let dir = root.join("temporary-workflows/fixture");
    std::fs::create_dir_all(&dir).unwrap();
    let placement = json!({"target": {}, "workspace": "fixture"});
    std::fs::write(
        dir.join("workflow.json"),
        serde_json::to_vec(&json!({
            "id": "fixture",
            "nodes": [
                {"id": "placed", "kind": "plugin", "pluginId": "noko/json-compose", "placement": placement},
                {"id": "get", "kind": "plugin", "pluginId": "noko/json-compose", "placement": placement}
            ],
            "steps": [{"id": "placed", "nodeId": "placed"}, {"id": "get", "nodeId": "get"}],
            "transitions": [{"fromStepId": "placed", "target": {"kind": "local", "toStepId": "get"}}]
        }))
        .unwrap(),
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
    let remote = Arc::new(KilledRemote::default());
    remote.kill_second.store(true, Ordering::SeqCst);
    let factory = Arc::new(InlineCatalogFactory {
        catalog,
        selectors: [("fixture".into(), (origin.clone(), wid.clone()))].into(),
        plugins: PluginCatalog {
            allowed: [PluginId::new("noko/json-compose").unwrap()].into(),
        },
        actions: vec![],
        max_loop_iterations: 0,
        ports: InlineDispatchPorts {
            clock: clock.clone(),
            monitored: Arc::new(Ports),
            monitored_factory: None,
            output: Arc::new(Ports),
            projector: Arc::new(Ports),
            plugin_resolver: None,
            plugin_executor: None,
            distributed: Some(remote.clone()),
            inputs: BTreeMap::new(),
        },
    });
    let builtins = BuiltinPorts {
        root: root.clone(),
        grants: [(
            (origin.clone(), wid.clone()),
            WorkflowGrants {
                caller_ceiling: ScopeSet::default(),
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
        registry: noko_plugin::invocation::PluginInvocationRegistry::new(),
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
    let lock_dir = root.join("locks");
    std::fs::create_dir(&lock_dir).unwrap();
    let locks = Arc::new(noko_graphql::execution::SessionExecutionLockRegistry::new(
        noko_fsafe::Root::open(&lock_dir, true, None).unwrap(),
        root.join("runtime-message-log.sqlite"),
    ));
    let schema_for = |store: &Arc<SqliteStore>| {
        let provider = Arc::new(
            SqliteExecutionProvider::new(store.clone(), composed.clone(), clock.clone())
                .with_execution_locks(locks.clone()),
        );
        Schema::build(
            ExecutionQuery(provider.clone()),
            ExecutionMutation(provider),
            EmptySubscription,
        )
        .finish()
    };
    let principal = ExecutionPrincipal::for_test("owner", Scope::Operate, true);
    // The process that drives the run is a runtime that is then killed.
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .unwrap();
    let api = schema_for(&store);
    let request = Request::new("mutation { executeWorkflow(input: {workflowName: \"fixture\", maxSteps: 4}) { sessionId status } }")
        .data(principal.clone());
    runtime.spawn(async move {
        let _ = api.execute(request).await;
    });
    tokio::time::timeout(Duration::from_secs(60), async {
        while remote.calls.load(Ordering::SeqCst) < 2 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the second placed step must start");
    runtime.shutdown_background();
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(remote.calls.load(Ordering::SeqCst), 2);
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
    // The run was launched under a claim.
    let claims: i64 = store
        .immediate_transaction(|tx| {
            Ok(tx
                .connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_session_claims WHERE session_id=?1",
                    params![id.as_str()],
                    |row| row.get(0),
                )
                .unwrap())
        })
        .unwrap();
    assert_eq!(claims, 1, "a placed run must launch claimed");
    let before = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(before.status, noko_session::SessionStatus::Running);
    let running = before.executions.last().unwrap().clone();
    assert_eq!(running.step_id.as_str(), "get");
    drop(store);

    // The process restarts: an unacknowledged resume is refused.
    let store = Arc::new(SqliteStore::from_database(schema::open(&root).unwrap()));
    let api = schema_for(&store);
    let plain = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}) {{ sessionId status }} }}",
        id.as_str()
    );
    let refused = api
        .execute(Request::new(plain).data(principal.clone()))
        .await;
    let message = format!("{:?}", refused.errors);
    assert!(
        message.contains("INTERRUPTED_STEP_UNKNOWN_EFFECT")
            && message.contains("get")
            && message.contains("placed"),
        "{message}"
    );
    assert_eq!(remote.calls.load(Ordering::SeqCst), 2, "nothing ran again");
    assert_eq!(
        SessionStore::load(store.as_ref(), &id).unwrap().status,
        noko_session::SessionStatus::Running
    );

    // Acknowledging the interrupted execution runs the placed step again.
    let acknowledged = format!(
        "mutation {{ resumeSession(input: {{workflowId: \"fixture\", sessionId: \"{}\"}}, \
         options: {{acknowledgeInterruptedExecutions: [\"{}\"]}}) {{ sessionId status }} }}",
        id.as_str(),
        running.execution_id.as_str()
    );
    let resumed = api
        .execute(Request::new(acknowledged).data(principal))
        .await;
    assert!(resumed.errors.is_empty(), "{:?}", resumed.errors);
    assert_eq!(
        resumed.data.into_json().unwrap()["resumeSession"]["status"],
        "completed"
    );
    assert_eq!(remote.calls.load(Ordering::SeqCst), 3);
    let after = store.load_owned_snapshot(&id, "owner").unwrap().unwrap().1;
    assert_eq!(after.status, noko_session::SessionStatus::Completed);
}
