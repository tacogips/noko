use super::*;
use noko_graphql::execution::{
    ExecuteWorkflowInput, ExecutionPrincipal, ExecutionProvider, ResumeSessionInput,
};
use noko_session::{SessionId, SessionStatus, SessionStore};
use noko_workflow::instance::{NodePatch, configuration::Definition};

#[tokio::test]
async fn composed_instance_recovery_rejects_drift_and_resumes_unchanged() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let app_root = root.join("app");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let flow = root.join("seed-workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","nodes":[{"id":"run","kind":"projection"}],"steps":[{"id":"run","nodeId":"run"}]}"#).unwrap();
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        home,
        root.clone(),
        app_root,
        root.join("noko"),
    );
    let mut instance = Definition {
        identity: "alpha".into(),
        workflow_id: "fixture".into(),
        source_identity: None,
        display_name: None,
        configuration: Default::default(),
    };
    let save = |instance: &Definition| {
        crate::composition::instances::store::modify(
            &ctx.home,
            &ctx.cwd,
            "alpha",
            "project",
            None,
            |_| Ok(Some(instance.clone())),
        )
        .unwrap()
    };
    save(&instance);
    let store = LocalSessionStore::open(&ctx).unwrap();
    crate::composition::execution::resolve::test_support::register_bundle(&store, &flow);
    let provider = build(&ctx, &root, &store, &PluginInvocationRegistry::new())
        .await
        .unwrap()
        .provider;
    let owner = ExecutionPrincipal::local_host_owner();
    let launched = provider
        .execute_workflow(
            &owner,
            ExecuteWorkflowInput {
                topic: None,
                workflow_name: "fixture".into(),
                runtime_variables: None,
                instance_identity: Some("alpha".into()),
                node_patch: None,
                max_steps: None,
                max_concurrency: None,
                max_loop_iterations: Some(2),
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            },
        )
        .await
        .unwrap();
    let id = SessionId::new(&launched.session_id).unwrap();
    let mut snapshot = store.store.load(&id).unwrap();
    assert_eq!(snapshot.status, SessionStatus::Completed);
    assert!(!snapshot.executions.is_empty());
    snapshot.status = SessionStatus::Running;
    snapshot.current_step_id = Some(noko_workflow::model::StepId::new("run").unwrap());
    store.store.save(&snapshot).unwrap();
    instance
        .configuration
        .node_patches
        .insert("run".into(), NodePatch::default());
    save(&instance);
    let request = ResumeSessionInput {
        workflow_id: "fixture".into(),
        session_id: id.to_string(),
        manager_session_id: None,
    };
    let rejection = provider
        .resume_session(&owner, request.clone())
        .await
        .err()
        .expect("drifted instance must be rejected");
    assert_eq!(rejection.code, "SESSION_CONTROL_UNAVAILABLE");
    assert_eq!(
        store.store.load(&id).unwrap().status,
        SessionStatus::Running
    );
    instance.configuration.node_patches.clear();
    save(&instance);
    provider.resume_session(&owner, request).await.unwrap();
    let resumed = store.store.load(&id).unwrap();
    assert_eq!(resumed.status, SessionStatus::Completed, "{resumed:?}");
}

#[tokio::test]
async fn composed_instance_applies_configured_loop_limit_to_runner() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let app_root = root.join("app");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&app_root).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let flow = root.join("seed-workflows/fixture");
    std::fs::create_dir_all(&flow).unwrap();
    std::fs::write(flow.join("workflow.json"), r#"{"id":"fixture","defaults":{"maxLoopIterations":2},"nodes":[{"id":"run","kind":"projection"}],"steps":[{"id":"run","nodeId":"run"}],"transitions":[{"fromStepId":"run","target":{"kind":"local","toStepId":"run"}}]}"#).unwrap();
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        home,
        root.clone(),
        app_root,
        root.join("noko"),
    );
    let instance = Definition {
        identity: "alpha".into(),
        workflow_id: "fixture".into(),
        source_identity: None,
        display_name: None,
        configuration: Default::default(),
    };
    crate::composition::instances::store::modify(
        &ctx.home,
        &ctx.cwd,
        "alpha",
        "project",
        None,
        |_| Ok(Some(instance)),
    )
    .unwrap();
    let store = LocalSessionStore::open(&ctx).unwrap();
    crate::composition::execution::resolve::test_support::register_bundle(&store, &flow);
    let provider = build(&ctx, &root, &store, &PluginInvocationRegistry::new())
        .await
        .unwrap()
        .provider;
    let launched = provider
        .execute_workflow(
            &ExecutionPrincipal::local_host_owner(),
            ExecuteWorkflowInput {
                topic: None,
                workflow_name: "fixture".into(),
                runtime_variables: None,
                instance_identity: Some("alpha".into()),
                node_patch: None,
                max_steps: None,
                max_concurrency: None,
                max_loop_iterations: None,
                disable_default_loop_guard: None,
                default_timeout_ms: None,
                bot_id: None,
                stall_recovery: None,
            },
        )
        .await
        .unwrap();
    let snapshot = store
        .store
        .load(&SessionId::new(&launched.session_id).unwrap())
        .unwrap();
    assert_eq!(snapshot.status, SessionStatus::Failed);
    assert_eq!(
        snapshot.failure_kind,
        Some(noko_session::FailureKind::MaxStepsExceeded)
    );
    assert_eq!(snapshot.executions.len(), 3);
}
