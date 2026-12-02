//! A complete local launch with a synthetic Apple Container CLI.
#![cfg(target_os = "macos")]
use super::*;
use crate::composition::execution::{
    build::{LocalExecutionConfig, build_with_actions},
    host_overrides::HostOverrides,
    resolve::WorkflowRef,
};
use noko_procrun::{
    CommandSpec, ProcessReport, ProcessRunner, ProcrunError, RunResult, ShutdownProof,
};
use noko_registry::catalog::WorkflowScope;
use std::{os::unix::fs::PermissionsExt, sync::Mutex};

#[derive(Default)]
struct FakeRunner(Mutex<Vec<Vec<String>>>);
impl ProcessRunner for FakeRunner {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>,
    > {
        Box::pin(async move {
            let mut result = RunResult::default();
            match spec.args.first().map(String::as_str) {
                Some("--version") => result.stdout = b"container CLI version 9.9.9 (build: release, commit: x)\n".to_vec(),
                Some("image") => result.stdout = br#"[{"configuration":{"descriptor":{"digest":"sha256:855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca"}}}]"#.to_vec(),
                Some("inspect") => result.stdout = serde_json::to_vec(&json!([{"id": spec.args[1]}])).unwrap(),
                _ => {}
            }
            self.0.lock().unwrap().push(spec.args);
            Ok(result)
        })
    }
    fn run_with_shutdown<'a>(
        &'a self,
        spec: CommandSpec,
        cancel: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ProcessReport> + Send + 'a>> {
        Box::pin(async move {
            ProcessReport {
                result: self.run(spec, cancel).await,
                shutdown: ShutdownProof::ConfirmedStopped,
                owner: None,
            }
        })
    }
}

#[tokio::test]
async fn local_execution_completes_admitted_container_with_fake_runner() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in ["home", "work", "app", "workflow", "libexec"] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
    let cli = root.join("libexec/container");
    std::fs::copy("/usr/bin/true", &cli).unwrap();
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    std::fs::create_dir(root.join("home/.noko")).unwrap();
    let config = root.join("home/.noko/config.toml");
    std::fs::write(&config, format!("[sandbox.apple_container]\nenabled=true\ncli_path={:?}\nallowed_versions=['9.9.9']\ntrust_admin_group=true\n", cli.to_str().unwrap())).unwrap();
    std::fs::set_permissions(config, std::fs::Permissions::from_mode(0o600)).unwrap();
    let registry = root.join("app/containers.toml");
    std::fs::write(&registry, format!("[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath={:?}\n", cli.to_str().unwrap())).unwrap();
    std::fs::set_permissions(registry, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::write(root.join("workflow/workflow.json"), r#"{"id":"fixture","nodeRegistry":[{"id":"n","nodeFile":"node.json"}],"steps":[{"id":"s","nodeId":"n"}]}"#).unwrap();
    std::fs::write(
        root.join("workflow/node.json"),
        r#"{"nodeType":"container","container":{"profile":"fixture","command":["/bin/true"]}}"#,
    )
    .unwrap();
    let ctx = Composition {
        env: [("NOKO_DEFAULT_CONTAINER_PROFILE".into(), "fixture".into())].into(),
        home: root.join("home"),
        cwd: root.join("work"),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let store = LocalSessionStore::open(Some(&root.join("sessions")), &ctx).unwrap();
    let runner = Arc::new(FakeRunner::default());
    let (execution, name, _) = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Path(root.join("workflow")),
            scope: WorkflowScope::Auto,
        },
        vec![],
        &[],
        &HostOverrides {
            native_test_runner: Some(runner.clone()),
            ..Default::default()
        },
        None,
    )
    .await
    .unwrap();
    let mut request = input();
    request.workflow_name = name;
    let result = execution
        .launch(request, LaunchControls::default())
        .await
        .unwrap();
    assert_eq!(result.status, "completed");
    assert!(
        runner
            .0
            .lock()
            .unwrap()
            .iter()
            .any(|args| args.first().is_some_and(|v| v == "run"))
    );
}
