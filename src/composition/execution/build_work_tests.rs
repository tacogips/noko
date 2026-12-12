use super::{BuildError, LocalExecutionConfig, build_for_work, build_with_identity};
use crate::composition::{
    Composition, execution::resolve::WorkflowRef, session_store::LocalSessionStore,
};
use noko_registry::catalog::WorkflowScope;
use std::{num::NonZeroUsize, sync::Arc};

struct Harness {
    _temp: tempfile::TempDir,
    ctx: Composition,
}

impl Harness {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let home = root.join("home");
        let cwd = root.join("work");
        let app_root = root.join("app");
        for path in [&home, &cwd, &app_root] {
            std::fs::create_dir(path).unwrap();
        }
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&app_root, std::fs::Permissions::from_mode(0o700)).unwrap();
        let workflow = cwd.join("fixture");
        std::fs::create_dir(&workflow).unwrap();
        std::fs::write(workflow.join("workflow.json"), serde_json::json!({
            "id": "fixture",
            "nodes": [
                {"id":"s", "kind":"plugin", "pluginId":"noko/handover-request", "version":"1", "config":{"reason":"userInputRequired", "resumeStepId":"next"}},
                {"id":"next", "kind":"plugin", "pluginId":"noko/json-compose", "version":"1", "config":{}}
            ],
            "steps": [{"id":"s", "nodeId":"s"}, {"id":"next", "nodeId":"next"}],
            "transitions": [{"fromStepId":"s", "target":{"kind":"local", "toStepId":"next"}}]
        }).to_string()).unwrap();
        let env =
            crate::composition::execution::resolve::test_support::isolated_config_env(&root, "");
        let ctx = Composition::from_parts(
            Default::default(),
            env,
            home,
            cwd,
            app_root,
            root.join("noko"),
        );
        let store = LocalSessionStore::open(&ctx).unwrap();
        crate::composition::execution::resolve::test_support::register_bundle(&store, &workflow);
        Self { _temp: temp, ctx }
    }

    fn config(&self) -> LocalExecutionConfig {
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: self.ctx.cwd.clone(),
            store: LocalSessionStore::open(&self.ctx).unwrap(),
            artifact_root: self.ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Registered("fixture".into()),
            scope: WorkflowScope::Auto,
        }
    }
}

#[tokio::test]
async fn work_build_admits_handover_request() {
    let h = Harness::new();
    let (execution, name, _) = build_for_work(&h.ctx, h.config()).await.unwrap();
    assert_eq!(execution.resolve_definition(&name).unwrap().name, name);
}

#[tokio::test]
async fn plain_build_rejects_handover_request() {
    let h = Harness::new();
    let result: Result<_, BuildError> = build_with_identity(&h.ctx, h.config()).await;
    assert!(result.is_err());
}

#[tokio::test]
async fn claimed_executor_shares_store() {
    let h = Harness::new();
    let (execution, _, _) = build_for_work(&h.ctx, h.config()).await.unwrap();
    let host = Arc::new(
        noko_graphql::handover::RuntimeHandoverHost::new(
            vec![],
            NonZeroUsize::new(1).unwrap(),
            NonZeroUsize::new(1).unwrap(),
        )
        .unwrap(),
    );
    let executor = execution.claimed_executor(host);
    assert!(Arc::ptr_eq(&execution.sqlite_store(), &executor.store));
}
