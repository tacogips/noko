use super::*;
use noko_graphql::execution::{
    ExecuteWorkflowInput, ExecutionPrincipal, LaunchControls, ResumeSessionInput,
};
use noko_session::{NestedInvocationStore, SessionId};
use std::time::Duration;

#[tokio::test]
async fn execution_factory_external_callee_resume_fences_drift() {
    run_resume_scenario(false).await;
    run_resume_scenario(true).await;
}

async fn run_resume_scenario(drift: bool) {
    let cwd = std::fs::canonicalize(".").unwrap();
    let child_root = cwd.join(".fanout-drift-child").is_file().then_some(cwd);
    let temp = child_root.is_none().then(|| tempfile::tempdir().unwrap());
    let root = child_root.unwrap_or_else(|| temp.as_ref().unwrap().path().canonicalize().unwrap());
    let app = root.join("app");
    let home = root.join("home");
    std::fs::create_dir_all(&app).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let workflows = root.join("seed-workflows");
    for name in ["parent", "worker"] {
        std::fs::create_dir_all(workflows.join(name)).unwrap();
    }
    std::fs::write(workflows.join("parent/workflow.json"), serde_json::json!({
        "id":"parent", "nodes":[{"id":"source","kind":"projection"},{"id":"join","kind":"projection"}],
        "steps":[{"id":"source","nodeId":"source"},{"id":"join","nodeId":"join"}],
        "transitions":[{"fromStepId":"source","target":{"kind":"fanout","targetStepId":"worker","joinStepId":"join","externalWorkflowId":"worker","fanoutDecl":{"groupId":"g","itemsFrom":"/items","failurePolicy":"collect-all","concurrency":1}}}]
    }).to_string()).unwrap();
    let worker = workflows.join("worker/workflow.json");
    std::fs::write(&worker, r#"{"id":"worker","nodes":[{"id":"worker","kind":"projection"}],"steps":[{"id":"worker","nodeId":"worker"}]}"#).unwrap();
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        home,
        root.clone(),
        app,
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    if temp.is_some() {
        crate::composition::execution::resolve::test_support::register_bundle(
            &store,
            &workflows.join("parent"),
        );
        crate::composition::execution::resolve::test_support::register_bundle(
            &store,
            &workflows.join("worker"),
        );
    }
    let assembly = build(&ctx, &root, &store, &PluginInvocationRegistry::new())
        .await
        .unwrap();
    let provider = assembly.provider;
    let principal = ExecutionPrincipal::local_host_owner();
    let input = ExecuteWorkflowInput {
        topic: None,
        workflow_name: "parent".into(),
        runtime_variables: noko_graphql::registry::WorkflowJsonObject::new(
            serde_json::json!({"items": (0..16).collect::<Vec<_>>() }),
        ),
        instance_identity: None,
        node_patch: None,
        max_steps: None,
        max_concurrency: None,
        max_loop_iterations: None,
        disable_default_loop_guard: None,
        default_timeout_ms: None,
        bot_id: None,
        stall_recovery: None,
    };
    if temp.is_none() {
        // Do not let the parent poll SQLite while this process is still probing
        // and opening the same store: the probe deliberately detects mutation.
        std::fs::write(root.join(".fanout-store-ready"), "").unwrap();
        let _ = provider
            .execute_controlled_workflow(&principal, input, None, LaunchControls::default())
            .await;
        return;
    }
    struct ChildGuard(std::process::Child);
    impl Drop for ChildGuard {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    std::fs::write(root.join(".fanout-drift-child"), "").unwrap();
    let mut child = ChildGuard(std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "composition::execution_factory::fanout_tests::execution_factory_external_callee_resume_fences_drift", "--nocapture"])
        .current_dir(&root)
        .spawn().unwrap());
    let session = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            if !root.join(".fanout-store-ready").is_file() {
                assert!(
                    child.0.try_wait().unwrap().is_none(),
                    "launch child exited before opening its store"
                );
                tokio::time::sleep(Duration::from_millis(5)).await;
                continue;
            }
            let session = store
                .store
                .transaction(|tx| {
                    let mut statement = tx
                        .connection()
                        .prepare(
                            "SELECT parent_session_id FROM workflow_nested_invocations LIMIT 1",
                        )
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                    let mut rows = statement
                        .query([])
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?;
                    rows.next()
                        .map_err(|e| noko_session::StoreError::Backend(e.to_string()))?
                        .map(|row| {
                            row.get::<_, String>(0)
                                .map_err(|e| noko_session::StoreError::Backend(e.to_string()))
                        })
                        .transpose()
                })
                .unwrap();
            if let Some(session) = session {
                let id = SessionId::new(&session).unwrap();
                let staged = store
                    .store
                    .try_load_owned_snapshot(&id, principal.id())
                    .unwrap()
                    .is_some_and(|(_, snapshot)| {
                        snapshot.executions.iter().any(|execution| {
                            execution.status == noko_session::ExecutionStatus::Running
                                && execution.accepted_output.is_some()
                                && execution.pending_route_publication().is_some()
                        })
                    });
                if staged {
                    break session;
                }
            }
            assert!(
                child.0.try_wait().unwrap().is_none(),
                "launch child exited before pinning"
            );
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("external callee pin must be persisted");
    child.0.kill().unwrap();
    child.0.wait().unwrap();
    let id = SessionId::new(&session).unwrap();
    let before = store.store.list_by_parent(&id).unwrap();
    assert!(!before.is_empty());
    if drift {
        std::fs::write(&worker, r#"{"id":"worker","nodes":[{"id":"worker","kind":"projection"},{"id":"changed","kind":"projection"}],"steps":[{"id":"worker","nodeId":"worker"}]}"#).unwrap();
        crate::composition::execution::resolve::test_support::register_bundle(
            &store,
            &workflows.join("worker"),
        );
    }
    let result = provider
        .resume_controlled(
            &principal,
            ResumeSessionInput {
                workflow_id: "parent".into(),
                session_id: session,
                manager_session_id: None,
            },
            LaunchControls::default(),
        )
        .await;
    if drift {
        assert_eq!(result.err().unwrap().code, "EXTERNAL_CALLEE_DRIFT");
        let after = store.store.list_by_parent(&id).unwrap();
        assert_eq!(before.len(), after.len());
        for (old, new) in before.iter().zip(&after) {
            assert_eq!(
                old.reservation, new.reservation,
                "resume dispatched a new callee"
            );
            assert_eq!(
                new.recovery_reason.as_deref(),
                Some("external_callee_drift")
            );
        }
    } else {
        assert!(
            result
                .as_ref()
                .is_ok_and(|payload| payload.status.as_deref() == Some("completed")),
            "unchanged callee did not resume: {:?}",
            result.as_ref().err()
        );
    }
}
