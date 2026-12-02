use super::*;
use crate::composition::execution::resolve::{WorkflowRef, resolve};
use noko_workflow::model::WorkflowId;

#[test]
fn external_callee_rejects_hidden_entry_and_untrusted_owner() {
    use noko_registry::{
        catalog::{Catalog, CatalogScope, DirectSource},
        mutable::MutableRegistry,
    };
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let dir = root.join("worker");
    std::fs::create_dir(&dir).unwrap();
    std::fs::write(
        dir.join("workflow.json"),
        r#"{"id":"worker","nodes":[],"steps":[]}"#,
    )
    .unwrap();
    let home = root.join("home");
    let catalog = Catalog::new(
        root.clone(),
        home.clone(),
        MutableRegistry::new(home.join("temporary-workflows"), root.join("tmp")),
    )
    .with_direct_sources(vec![DirectSource {
        scope: CatalogScope::User,
        name: "worker".into(),
        directory: dir,
    }]);
    let resolver = CatalogCalleeResolver {
        catalog: Arc::new(catalog),
        owner: ExecutionPrincipal::local_host_owner(),
        plugin_catalog: PluginCatalog::default(),
        actions: Vec::new(),
        prepared: std::sync::Mutex::new(Default::default()),
    };
    let caller = WorkflowId::new("parent").unwrap();
    let worker = WorkflowId::new("worker").unwrap();
    assert!(matches!(
        resolver.resolve(&CalleeRequest {
            caller_workflow_id: &caller,
            parent_session_id: None,
            callee_workflow_id: &worker
        }),
        Err(CalleeResolutionError::Unauthorized)
    ));
    let untrusted = CatalogCalleeResolver {
        owner: ExecutionPrincipal::for_test("untrusted", noko_graphql::Scope::Admin, false),
        ..resolver
    };
    assert!(matches!(
        untrusted.resolve(&CalleeRequest {
            caller_workflow_id: &caller,
            parent_session_id: None,
            callee_workflow_id: &worker,
        }),
        Err(CalleeResolutionError::Unauthorized)
    ));
}

#[test]
fn external_callee_resolves_catalog_bundle_and_rejects_missing() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let dir = root.join("worker");
    std::fs::create_dir(&dir).unwrap();
    std::fs::write(
        dir.join("workflow.json"),
        r#"{"id":"worker","nodes":[],"steps":[]}"#,
    )
    .unwrap();
    let resolved = resolve(WorkflowRef::Path(dir), &root, &root, WorkflowScope::Auto).unwrap();
    let resolver = CatalogCalleeResolver {
        catalog: resolved.catalog,
        owner: ExecutionPrincipal::local_host_owner(),
        plugin_catalog: PluginCatalog::default(),
        actions: Vec::new(),
        prepared: std::sync::Mutex::new(Default::default()),
    };
    let caller = WorkflowId::new("parent").unwrap();
    let worker = WorkflowId::new("worker").unwrap();
    let request = CalleeRequest {
        caller_workflow_id: &caller,
        parent_session_id: None,
        callee_workflow_id: &worker,
    };
    let loaded = resolver.resolve(&request).unwrap();
    assert_eq!(loaded.definition.authored().id, worker);
    assert!(loaded.authority.starts_with("Project:"));
    let missing = WorkflowId::new("missing").unwrap();
    let request = CalleeRequest {
        callee_workflow_id: &missing,
        ..request
    };
    assert!(matches!(
        resolver.resolve(&request),
        Err(CalleeResolutionError::Unknown)
    ));
}

struct Project {
    _temp: tempfile::TempDir,
    ctx: crate::composition::Composition,
    store: crate::composition::session_store::LocalSessionStore,
    scenario: std::path::PathBuf,
    worker: std::path::PathBuf,
    parent_name: String,
}

impl Project {
    fn new() -> Self {
        use std::os::unix::fs::PermissionsExt;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let app = root.join("app");
        let project = root.join("project");
        let home = root.join("home");
        for path in [&app, &project, &home] {
            std::fs::create_dir(path).unwrap();
        }
        std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
        let workflows = project.join(".noko/workflows");
        let parent = workflows.join("parent");
        let worker = workflows.join("worker");
        std::fs::create_dir_all(&parent).unwrap();
        std::fs::create_dir_all(&worker).unwrap();
        std::fs::write(parent.join("workflow.json"), serde_json::json!({
            "id":"parent",
            "nodes":[{"id":"src","kind":"agent"},{"id":"join","kind":"agent"},{"id":"w1","kind":"agent"}],
            "transitions":[{"fromStepId":"src","target":{"kind":"fanout","targetStepId":"w1","joinStepId":"join","externalWorkflowId":"worker","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":"collect-all","concurrency":1}}}]
        }).to_string()).unwrap();
        std::fs::write(worker.join("workflow.json"), serde_json::json!({
            "id":"worker","nodes":[{"id":"w1","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}]
        }).to_string()).unwrap();
        let scenario = root.join("scenario.json");
        std::fs::write(
            &scenario,
            serde_json::json!({"mode":"strict","nodes":{
                "src":[{"output":{"items":["first"]}}],
                "join":[{"output":{}}],
                "w1":[{"output":{"worker":"result"}}]
            }})
            .to_string(),
        )
        .unwrap();
        let ctx = crate::composition::Composition {
            env: Default::default(),
            home,
            cwd: project,
            app_root: app,
            executable: root.join("noko"),
        };
        let store = crate::composition::session_store::LocalSessionStore::open(
            Some(&root.join("sessions")),
            &ctx,
        )
        .unwrap();
        Self {
            _temp: temp,
            ctx,
            store,
            scenario,
            worker,
            parent_name: "parent".into(),
        }
    }
    async fn build(
        self,
    ) -> (
        Result<
            crate::composition::execution::provider::LocalExecution,
            crate::composition::execution::build::BuildError,
        >,
        Arc<noko_store_sqlite::SqliteStore>,
        tempfile::TempDir,
    ) {
        let database = self.store.store.clone();
        let result = crate::composition::execution::build::build(
            &self.ctx,
            crate::composition::execution::build::LocalExecutionConfig {
                working_dir: self.ctx.cwd.clone(),
                store: self.store,
                artifact_root: self.ctx.app_root.join("artifacts"),
                scenario: Some(self.scenario),
                workflow_ref: if self.parent_name == "parent-directory" {
                    WorkflowRef::Path(self.ctx.cwd.join(".noko/workflows").join(&self.parent_name))
                } else {
                    WorkflowRef::Registered(self.parent_name)
                },
                scope: WorkflowScope::Auto,
            },
        )
        .await;
        (result, database, self._temp)
    }
}

#[tokio::test]
async fn external_callee_missing_worker_rejected_before_session() {
    let project = Project::new();
    std::fs::remove_dir_all(&project.worker).unwrap();
    let (result, store, _temp) = project.build().await;
    let execution = result.unwrap();
    let error = execution
        .launch(
            project_input(),
            noko_graphql::execution::LaunchControls::default(),
        )
        .await
        .err()
        .unwrap();
    assert_eq!(error.code, "INVALID_EXECUTION");
    assert!(error.message.contains("external callee admission failed"));
    assert_eq!(session_count(&store), 0);
}

#[tokio::test]
async fn external_callee_project_worker_output_reaches_join() {
    let (execution, _, _temp) = Project::new().build().await;
    let execution = execution.unwrap();
    let mut input = project_input();
    input.workflow_name = "parent".into();
    let result = execution
        .launch(input, noko_graphql::execution::LaunchControls::default())
        .await
        .unwrap();
    let snapshot = execution
        .snapshot(&noko_session::SessionId::new(&result.session_id).unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(result.status, "completed", "{snapshot:#?}");
    let join = snapshot
        .messages
        .iter()
        .find_map(|message| message.payload.get("fanoutJoin"))
        .unwrap();
    assert_eq!(
        join["branches"][0]["output"],
        serde_json::json!({"worker":"result"})
    );
}

fn project_input() -> noko_graphql::execution::ExecuteWorkflowInput {
    noko_graphql::execution::ExecuteWorkflowInput {
        workflow_name: "parent".into(),
        runtime_variables: None,
        instance_identity: None,
        node_patch: None,
        max_steps: None,
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    }
}
fn session_count(store: &noko_store_sqlite::SqliteStore) -> i64 {
    store
        .transaction(|tx| {
            tx.connection()
                .query_row(
                    "SELECT COUNT(*) FROM workflow_runtime_snapshots",
                    [],
                    |row| row.get(0),
                )
                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
        })
        .unwrap()
}

#[test]
fn external_callee_worker_drift_after_interruption_is_rejected() {
    let mut project = Project::new();
    let workflows = project.ctx.cwd.join(".noko/workflows");
    std::fs::rename(workflows.join("parent"), workflows.join("parent-directory")).unwrap();
    project.parent_name = "parent-directory".into();
    let scoped_workflows = workflows.join("parent-directory/.noko/workflows");
    std::fs::create_dir_all(&scoped_workflows).unwrap();
    let worker = scoped_workflows.join("worker");
    std::fs::rename(&project.worker, &worker).unwrap();
    std::fs::write(
        &project.scenario,
        serde_json::json!({"mode":"strict","nodes":{
            "src":[{"output":{"items":["first"]}}],
            "join":[{"output":{}}],
            "w1":[{"delayMs":30000,"output":{"worker":"result"}}]
        }})
        .to_string(),
    )
    .unwrap();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let (execution, store, _temp, session_id) = runtime.block_on(async {
        let (execution, store, temp) = project.build().await;
        let execution = Arc::new(execution.unwrap());
        let (tx, rx) = tokio::sync::oneshot::channel();
        let launch_execution = execution.clone();
        let task = tokio::spawn(async move {
            launch_execution
                .launch(
                    {
                        let mut input = project_input();
                        input.workflow_name = "parent-directory".into();
                        input
                    },
                    noko_graphql::execution::LaunchControls {
                        cancel: None,
                        session_started: Some(tx),
                    },
                )
                .await
        });
        let session_id = match rx.await {
            Ok(id) => id,
            Err(error) => {
                let result = task.await;
                let detail = match result {
                    Ok(Err(rejection)) => format!("{}: {}", rejection.code, rejection.message),
                    Ok(Ok(_)) => "launch returned without starting".into(),
                    Err(join) => join.to_string(),
                };
                panic!("session did not start: {error}; launch: {detail}");
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(10), async {
            loop {
                let entries = noko_session::NestedInvocationStore::list_by_parent(
                    store.as_ref(),
                    &noko_session::SessionId::new(&session_id).unwrap(),
                )
                .unwrap();
                let running = entries.iter().any(|entry| {
                    store
                        .try_load_owned_snapshot(
                            &entry.reservation.child_session_id,
                            super::super::owner::local_owner().id(),
                        )
                        .ok()
                        .flatten()
                        .is_some_and(|(_, snapshot)| {
                            snapshot.executions.iter().any(|execution| {
                                execution.status == noko_session::ExecutionStatus::Running
                            })
                        })
                });
                if running {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("fanout pin was not created");
        task.abort();
        assert!(task.await.err().unwrap().is_cancelled());
        (execution, store, temp, session_id)
    });
    runtime.shutdown_timeout(std::time::Duration::from_secs(1));
    std::fs::write(worker.join("workflow.json"), serde_json::json!({
        "id":"worker","nodes":[{"id":"w1","kind":"agent","prompt":"changed","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}]
    }).to_string()).unwrap();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let error = runtime
        .block_on(execution.resume(
            noko_graphql::execution::ResumeSessionInput {
                workflow_id: "parent".into(),
                session_id: session_id.clone(),
                manager_session_id: None,
            },
            noko_graphql::execution::LaunchControls::default(),
        ))
        .err()
        .expect("drift must reject resume");
    assert_eq!(error.code, "EXTERNAL_CALLEE_DRIFT");
    let entries = noko_session::NestedInvocationStore::list_by_parent(
        store.as_ref(),
        &noko_session::SessionId::new(session_id).unwrap(),
    )
    .unwrap();
    assert!(
        entries
            .iter()
            .any(|entry| entry.recovery_reason.as_deref() == Some("external_callee_drift")),
        "{error:#?}\n{entries:#?}"
    );
}

#[tokio::test]
async fn external_callee_resume_prepares_healthy_callees_independently() {
    let project = Project::new();
    let parent = project.ctx.cwd.join(".noko/workflows/parent/workflow.json");
    let mut definition: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&parent).unwrap()).unwrap();
    let mut second = definition["transitions"][0].clone();
    second["target"]["externalWorkflowId"] = "worker2".into();
    definition["transitions"]
        .as_array_mut()
        .unwrap()
        .push(second);
    std::fs::write(parent, definition.to_string()).unwrap();
    let worker2 = project.worker.with_file_name("worker2");
    std::fs::create_dir(&worker2).unwrap();
    std::fs::write(
        worker2.join("workflow.json"),
        std::fs::read_to_string(project.worker.join("workflow.json"))
            .unwrap()
            .replace("worker", "worker2"),
    )
    .unwrap();
    let (execution, _, _temp) = project.build().await;
    let execution = execution.unwrap();
    let trusted = execution.factory.resolve("parent", None).unwrap();
    std::fs::remove_dir_all(worker2).unwrap();
    let preparer = execution.callee_preparer.as_ref().unwrap();
    preparer.prepare_resume(&trusted.definition).await.unwrap();
    assert_eq!(preparer.resolver.prepared.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn external_callee_rerun_prepares_driver() {
    let (execution, _, _temp) = Project::new().build().await;
    let execution = execution.unwrap();
    let launched = execution
        .launch(
            project_input(),
            noko_graphql::execution::LaunchControls::default(),
        )
        .await
        .unwrap();
    let result = execution
        .rerun(noko_graphql::execution::RerunSessionInput {
            workflow_id: "parent".into(),
            session_id: launched.session_id,
            step_id: "src".into(),
            manager_session_id: None,
        })
        .await;
    assert_eq!(result.err().unwrap().code, "UNSUPPORTED_RERUN");
}
