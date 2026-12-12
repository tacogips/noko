//! Tests observe the constructed host policy, before it is consumed by the host.
use super::*;
use crate::composition::execution::host_overrides::HostOverrides;
use std::{os::unix::fs::PermissionsExt, sync::Mutex};

struct FakeRunner;

#[test]
fn native_state_base_is_canonical_and_has_no_assembly_lease() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let first = create_native_state(&root).unwrap();
    let second = create_native_state(&root).unwrap();
    assert_eq!(first, second);
    assert_eq!(first, first.canonicalize().unwrap());
    assert!(std::fs::read_dir(first).unwrap().next().is_none());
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
    for (engine, declaration) in ["podman", "docker"].into_iter().flat_map(|engine| {
        [None, Some(Some(true)), Some(Some(false)), Some(None)].map(|d| (engine, d))
    }) {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for dir in ["home", "work", "app", "bin", "workflow"] {
            std::fs::create_dir(root.join(dir)).unwrap();
        }
        std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
        let docker = root.join("bin").join(engine);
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
        let mut env = crate::composition::execution::resolve::test_support::isolated_config_env(
            &root,
            &format!(
                "[sandbox.default_container]\nruntime = {:?}\nimage = \"fixture:latest\"\n",
                engine
            ),
        );
        env.insert(
            "PATH".into(),
            root.join("bin").to_string_lossy().into_owned(),
        );
        let ctx = Composition::from_parts(
            Default::default(),
            env,
            root.join("home"),
            cwd.clone(),
            root.join("app"),
            root.join("noko"),
        );
        let store = LocalSessionStore::open(&ctx).unwrap();
        let wf_id = crate::composition::execution::resolve::test_support::register_bundle(
            &store,
            &root.join("workflow"),
        );
        let observed = Arc::new(Mutex::new(vec![root.join("not-observed")]));
        let result = build_with_actions(
            &ctx,
            LocalExecutionConfig {
                sandbox_policy: None,
                working_dir: cwd.clone(),
                store,
                artifact_root: ctx.app_root.join("artifacts"),
                scenario: None,
                workflow_ref: WorkflowRef::Registered(wf_id),
                scope: WorkflowScope::Auto,
            },
            vec![],
            &[],
            &HostOverrides {
                native_test_runner: Some(Arc::new(FakeRunner)),
                container_inventory_runner: Some(Arc::new(
                    crate::composition::execution::host_overrides::FixtureImageProbe,
                )),
                native_observed_paths: Some(observed.clone()),
                ..Default::default()
            },
            None,
        )
        .await;
        let mounted = declaration == Some(Some(true)) || declaration == Some(None);
        // Docker on macOS shares no host path, and says so.
        if cfg!(target_os = "macos") && engine == "docker" && mounted {
            let error = result.err().expect("mount refused").to_string();
            assert!(error.contains("shares no host paths"), "{error}");
            continue;
        }
        assert!(
            result.is_ok(),
            "build failed for {engine} {declaration:?}: {:?}",
            result.err()
        );
        let paths = observed.lock().unwrap().clone();
        assert_eq!(
            paths,
            if mounted { vec![cwd] } else { vec![] },
            "declaration: {declaration:?}"
        );
        let state_root = ctx.app_root.join("native-state");
        // Provisioning a host does not allocate an execution lease.
        assert_eq!(std::fs::read_dir(&state_root).unwrap().count(), 0);
        drop(result);
        assert_eq!(std::fs::read_dir(state_root).unwrap().count(), 0);
    }
}
