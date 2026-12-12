use super::*;
use crate::composition::execution::resolve::{self, WorkflowRef};
use noko_workflow::model::WorkflowId;

#[test]
fn external_callee_rejects_hidden_entry_and_allows_its_untrusted_owner() {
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
        owner: ExecutionPrincipal::for_test("untrusted", noko_graphql::Scope::Admin, false),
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
    let (entry, _) = resolver
        .catalog
        .load_resolved(&WorkflowQuery {
            name: "worker".into(),
            scope: WorkflowScope::Auto,
            origin_id: None,
            include_deactivated: false,
        })
        .unwrap();
    assert!(
        resolver
            .catalog
            .owner_store()
            .owner(&entry.candidate.origin_id)
            .unwrap()
            .is_none(),
        "an untrusted principal must not provision an owner binding"
    );
    let local = CatalogCalleeResolver {
        owner: ExecutionPrincipal::local_host_owner(),
        ..resolver
    };
    assert!(
        local
            .resolve(&CalleeRequest {
                caller_workflow_id: &caller,
                parent_session_id: None,
                callee_workflow_id: &worker,
            })
            .is_ok()
    );
    let untrusted = CatalogCalleeResolver {
        owner: ExecutionPrincipal::for_test(
            ExecutionPrincipal::local_host_owner().id(),
            noko_graphql::Scope::Admin,
            false,
        ),
        ..local
    };
    assert!(
        untrusted
            .resolve(&CalleeRequest {
                caller_workflow_id: &caller,
                parent_session_id: None,
                callee_workflow_id: &worker,
            })
            .is_ok()
    );
}

#[test]
fn external_callee_user_scope_visibility_requires_matching_owner() {
    assert!(visible_to_owner(
        "alice",
        true,
        CatalogScope::User,
        Some("alice")
    ));
    assert!(!visible_to_owner(
        "bob",
        true,
        CatalogScope::User,
        Some("alice")
    ));
    assert!(!visible_to_owner("alice", false, CatalogScope::User, None));
    assert!(visible_to_owner(
        "alice",
        false,
        CatalogScope::User,
        Some("alice")
    ));
    assert!(!visible_to_owner(
        "bob",
        false,
        CatalogScope::User,
        Some("alice")
    ));
    assert!(!visible_to_owner(
        "alice",
        false,
        CatalogScope::Project,
        Some("alice")
    ));
}

#[test]
fn external_callee_resolver_enforces_bound_owner_across_definition_updates() {
    use noko_registry::{
        catalog::{Catalog, CatalogScope, DirectSource},
        mutable::MutableRegistry,
    };
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let dir = root.join("worker");
    std::fs::create_dir(&dir).unwrap();
    let workflow = dir.join("workflow.json");
    std::fs::write(&workflow, r#"{"id":"worker","nodes":[],"steps":[]}"#).unwrap();
    let home = root.join("home");
    let catalog = Arc::new(
        Catalog::new(
            root.clone(),
            home.clone(),
            MutableRegistry::new(home.join("temporary-workflows"), root.join("tmp")),
        )
        .with_direct_sources(vec![DirectSource {
            scope: CatalogScope::User,
            name: "worker".into(),
            directory: dir,
        }]),
    );
    let resolver = |id: &str| CatalogCalleeResolver {
        catalog: catalog.clone(),
        owner: ExecutionPrincipal::for_test(id, noko_graphql::Scope::Admin, false),
        plugin_catalog: PluginCatalog::default(),
        actions: Vec::new(),
        prepared: Mutex::new(Default::default()),
    };
    let caller = WorkflowId::new("parent").unwrap();
    let worker = WorkflowId::new("worker").unwrap();
    let request = CalleeRequest {
        caller_workflow_id: &caller,
        parent_session_id: None,
        callee_workflow_id: &worker,
    };
    assert!(matches!(
        resolver("alice").resolve(&request),
        Err(CalleeResolutionError::Unauthorized)
    ));
    let query = WorkflowQuery {
        name: "worker".into(),
        scope: WorkflowScope::Auto,
        origin_id: None,
        include_deactivated: false,
    };
    let (entry, bundle) = catalog.load_resolved(&query).unwrap();
    let definition = WorkflowDefinition::materialize(bundle.workflow).unwrap();
    let digest =
        noko_runner::runner::fanout::external::callee_digest(&definition, &bundle.node_payloads);
    catalog
        .owner_store()
        .bind_owner(&entry.candidate.origin_id, "alice", &digest)
        .unwrap();
    assert!(resolver("alice").resolve(&request).is_ok());
    assert!(matches!(
        resolver("bob").resolve(&request),
        Err(CalleeResolutionError::Unauthorized)
    ));
    std::fs::write(
        &workflow,
        r#"{"id":"worker","nodes":[{"id":"changed","kind":"agent"}],"steps":[]}"#,
    )
    .unwrap();
    assert!(resolver("alice").resolve(&request).is_ok());
    let owner_file = home.join("catalog-owners/owners.json");
    let mut legacy: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&owner_file).unwrap()).unwrap();
    legacy[&entry.candidate.origin_id]
        .as_object_mut()
        .unwrap()
        .remove("definition_digest");
    std::fs::write(&owner_file, serde_json::to_vec(&legacy).unwrap()).unwrap();
    assert!(resolver("alice").resolve(&request).is_ok());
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
    let env = resolve::test_support::isolated_config_env(&root, "");
    let ctx = crate::composition::Composition::from_parts(
        Default::default(),
        env,
        root.clone(),
        root.clone(),
        root.join("app"),
        root.join("noko"),
    );
    let store = crate::composition::session_store::LocalSessionStore::open(&ctx).unwrap();
    resolve::test_support::register_bundle(&store, &dir);
    let (resolved, _stage) =
        resolve::stage_db_catalog(&ctx, &store, "worker", WorkflowScope::Auto, false).unwrap();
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
        let env = resolve::test_support::isolated_config_env(&root, "");
        let ctx = crate::composition::Composition::from_parts(
            Default::default(),
            env,
            home,
            project,
            app,
            root.join("noko"),
        );
        let store = crate::composition::session_store::LocalSessionStore::open(&ctx).unwrap();
        Self {
            _temp: temp,
            ctx,
            store,
            scenario,
            worker,
            parent_name: "parent".into(),
        }
    }
    fn sync_workflows_to_db(&self) {
        let workflows = self.ctx.cwd.join(".noko/workflows");
        if let Ok(entries) = std::fs::read_dir(&workflows) {
            for entry in entries.flatten() {
                let path = entry.path();
                if path.join("workflow.json").is_file() {
                    resolve::test_support::register_bundle(&self.store, &path);
                }
            }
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
        self.sync_workflows_to_db();
        let database = self.store.store.clone();
        let result = crate::composition::execution::build::build(
            &self.ctx,
            crate::composition::execution::build::LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: self.ctx.cwd.clone(),
                store: self.store,
                artifact_root: self.ctx.app_root.join("artifacts"),
                scenario: Some(self.scenario),
                workflow_ref: WorkflowRef::Registered(self.parent_name),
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
        topic: None,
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
    let project = Project::new();
    let ctx_clone = project.ctx.clone();
    let scenario_clone = project.scenario.clone();
    let worker = project.worker.clone();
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
                    project_input(),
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
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let resume = || {
        runtime
            .block_on(execution.resume(
                noko_graphql::execution::ResumeSessionInput {
                    workflow_id: "parent".into(),
                    session_id: session_id.clone(),
                    manager_session_id: None,
                },
                noko_graphql::execution::LaunchControls::default(),
            ))
            .err()
            .expect("the resume must be refused")
    };
    // An unchanged callee: the refusal names the interrupted branch step.
    let refused = resume();
    assert_eq!(refused.code, "INTERRUPTED_STEP_UNKNOWN_EFFECT");
    assert!(refused.message.contains("step 'w1'"), "{}", refused.message);
    std::fs::write(worker.join("workflow.json"), serde_json::json!({
        "id":"worker","nodes":[{"id":"w1","kind":"agent","prompt":"changed","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}]
    }).to_string()).unwrap();
    let fresh_store =
        crate::composition::session_store::LocalSessionStore::open(&ctx_clone).unwrap();
    resolve::test_support::register_bundle(&fresh_store, &worker);
    let fresh_execution = runtime
        .block_on(crate::composition::execution::build::build(
            &ctx_clone,
            crate::composition::execution::build::LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: ctx_clone.cwd.clone(),
                store: fresh_store,
                artifact_root: ctx_clone.app_root.join("artifacts"),
                scenario: Some(scenario_clone),
                workflow_ref: WorkflowRef::Registered("parent".into()),
                scope: WorkflowScope::Auto,
            },
        ))
        .unwrap();
    let error = runtime
        .block_on(fresh_execution.resume(
            noko_graphql::execution::ResumeSessionInput {
                workflow_id: "parent".into(),
                session_id: session_id.clone(),
                manager_session_id: None,
            },
            noko_graphql::execution::LaunchControls::default(),
        ))
        .err()
        .expect("the resume must be refused");
    assert_eq!(error.code, "EXTERNAL_CALLEE_DRIFT");
    let entries = noko_session::NestedInvocationStore::list_by_parent(
        store.as_ref(),
        &noko_session::SessionId::new(&session_id).unwrap(),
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
async fn external_callee_prepares_drivers_for_nested_chain() {
    let project = Project::new();
    let mut scenario: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&project.scenario).unwrap()).unwrap();
    scenario["nodes"]["w2"] = serde_json::json!([{"output": {"leaf": "result"}}]);
    std::fs::write(&project.scenario, scenario.to_string()).unwrap();
    let parent = project.ctx.cwd.join(".noko/workflows/parent/workflow.json");
    let mut definition: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&parent).unwrap()).unwrap();
    definition["nodes"]
        .as_array_mut()
        .unwrap()
        .push(serde_json::json!({"id":"w2","kind":"agent"}));
    std::fs::write(parent, definition.to_string()).unwrap();
    std::fs::write(project.worker.join("workflow.json"), serde_json::json!({
        "id":"worker",
        "nodes":[
            {"id":"w1","kind":"agent"},
            {"id":"join","kind":"agent"},
            {"id":"w2","kind":"agent"}
        ],
        "transitions":[{"fromStepId":"w1","target":{"kind":"fanout","targetStepId":"w2","joinStepId":"join","externalWorkflowId":"leaf","fanoutDecl":{"groupId":"nested","itemsFrom":"/items","failurePolicy":"collect-all","concurrency":1}}}]
    }).to_string()).unwrap();
    let leaf = project.worker.with_file_name("leaf");
    std::fs::create_dir(&leaf).unwrap();
    std::fs::write(
        leaf.join("workflow.json"),
        r#"{"id":"leaf","nodes":[{"id":"w2","kind":"agent","agentSandbox":"read-only","agentToolPolicy":{"preset":"none"}}]}"#,
    )
    .unwrap();
    let (execution, _, _temp) = project.build().await;
    let execution = execution.unwrap();
    let trusted = execution.factory.resolve("parent", None).unwrap();
    let preparer = execution.callee_preparer.as_ref().unwrap();
    preparer.prepare(&trusted.definition).await.unwrap();
    let prepared = preparer.resolver.prepared.lock().unwrap();
    let ids: Vec<_> = prepared.keys().map(|key| key.0.as_str()).collect();
    assert_eq!(ids, ["leaf", "worker"]);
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
    let ctx_clone = project.ctx.clone();
    let scenario_clone = project.scenario.clone();
    let (execution, _, _temp) = project.build().await;
    let execution = execution.unwrap();
    let trusted = execution.factory.resolve("parent", None).unwrap();
    let fresh_store =
        crate::composition::session_store::LocalSessionStore::open(&ctx_clone).unwrap();
    noko_store_sqlite::workflows::delete_user_workflow(&fresh_store.store, "worker2").unwrap();
    let fresh_execution = crate::composition::execution::build::build(
        &ctx_clone,
        crate::composition::execution::build::LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx_clone.cwd.clone(),
            store: fresh_store,
            artifact_root: ctx_clone.app_root.join("artifacts"),
            scenario: Some(scenario_clone),
            workflow_ref: WorkflowRef::Registered("parent".into()),
            scope: WorkflowScope::Auto,
        },
    )
    .await
    .unwrap();
    let preparer = fresh_execution.callee_preparer.as_ref().unwrap();
    preparer.prepare_resume(&trusted.definition).await.unwrap();
    assert_eq!(preparer.resolver.prepared.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn external_fanout_rerun_runs_the_wave_again() {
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
    let rerun =
        result.unwrap_or_else(|rejection| panic!("{}: {}", rejection.code, rejection.message));
    assert_eq!(rerun.status.as_deref(), Some("completed"));
}
