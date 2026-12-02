//! Tests observe the constructed host policy, before it is consumed by the host.
use super::*;
use crate::composition::execution::host_overrides::HostOverrides;
use std::{os::unix::fs::PermissionsExt, sync::Mutex};

struct FakeRunner;

#[test]
fn native_state_is_canonical_and_distinct_per_run() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let first = create_native_state(&root).unwrap();
    let second = create_native_state(&root).unwrap();
    assert_ne!(first.path(), second.path());
    let first_path = first.path().to_owned();
    let second_path = second.path().to_owned();
    for state in [&first, &second] {
        assert_eq!(state.path(), state.path().canonicalize().unwrap());
        assert!(state.path().join("home").is_dir());
        assert!(state.path().join("tmp").is_dir());
    }
    let lifecycle = Arc::new(noko_adapter::NativeLifecycle::default());
    lifecycle.retain_resource(first);
    let another_owner = lifecycle.clone();
    drop(lifecycle);
    assert!(first_path.exists());
    drop(another_owner);
    assert!(!first_path.exists());
    assert!(second_path.exists());
    drop(second);
    assert!(!second_path.exists());
}
impl noko_procrun::ProcessRunner for FakeRunner {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Ok(noko_procrun::RunResult::default()) })
    }
}

#[tokio::test]
async fn native_workspace_read_paths_require_read_only_declaration() {
    for declaration in [None, Some(Some(true)), Some(Some(false)), Some(None)] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for dir in ["home", "work", "app", "bin", "workflow"] {
            std::fs::create_dir(root.join(dir)).unwrap();
        }
        std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
        let docker = root.join("bin/docker");
        std::fs::write(&docker, "#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(&docker, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(root.join("workflow/workflow.json"), r#"{"id":"fixture","nodes":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}"#).unwrap();
        let cwd = root.join("work");
        let container = match declaration {
            None => serde_json::json!("default"),
            Some(Some(read_only)) => {
                serde_json::json!({"runtime":"default", "mounts":[{"source":cwd, "target":cwd, "readOnly":read_only}]})
            }
            Some(None) => {
                serde_json::json!({"runtime":"default", "mounts":[{"source":cwd, "target":cwd}]})
            }
        };
        let payload = serde_json::json!({"nodeType":"container", "container":{"runtime":"default", "command":["/bin/echo", "hello"]}, "sandbox":{"backend":"container", "container":container}});
        std::fs::write(root.join("workflow/node.json"), payload.to_string()).unwrap();
        let ctx = Composition {
            env: [
                (
                    "PATH".into(),
                    root.join("bin").to_string_lossy().into_owned(),
                ),
                ("NOKO_DEFAULT_CONTAINER_RUNTIME".into(), "docker".into()),
                (
                    "NOKO_DEFAULT_CONTAINER_IMAGE".into(),
                    "fixture:latest".into(),
                ),
            ]
            .into(),
            home: root.join("home"),
            cwd: cwd.clone(),
            app_root: root.join("app"),
            executable: root.join("noko"),
        };
        let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
        let observed = Arc::new(Mutex::new(vec![root.join("not-observed")]));
        let result = build_with_actions(
            &ctx,
            LocalExecutionConfig {
                working_dir: cwd.clone(),
                store,
                artifact_root: ctx.app_root.join("artifacts"),
                scenario: None,
                workflow_ref: WorkflowRef::Path(root.join("workflow")),
                scope: WorkflowScope::Auto,
            },
            vec![],
            &[],
            &HostOverrides {
                native_test_runner: Some(Arc::new(FakeRunner)),
                native_observed_paths: Some(observed.clone()),
                ..Default::default()
            },
            None,
        )
        .await;
        assert!(
            result.is_ok(),
            "build failed for {declaration:?}: {:?}",
            result.err()
        );
        let paths = observed.lock().unwrap().clone();
        assert_eq!(
            paths,
            if declaration == Some(Some(true)) || declaration == Some(None) {
                vec![cwd]
            } else {
                vec![]
            },
            "declaration: {declaration:?}"
        );
        let state_root = ctx.app_root.join("native-state");
        assert_eq!(std::fs::read_dir(&state_root).unwrap().count(), 1);
        drop(result);
        assert_eq!(std::fs::read_dir(state_root).unwrap().count(), 0);
    }
}
