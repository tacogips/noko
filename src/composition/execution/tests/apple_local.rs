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
            // A content-addressed image exists only after it was built.
            let mut calls = self.0.lock().unwrap();
            if spec.args.get(1).is_some_and(|arg| arg == "inspect")
                && spec
                    .args
                    .get(2)
                    .is_some_and(|arg| arg.starts_with("noko-build:"))
                && !calls
                    .iter()
                    .any(|call| call.first().is_some_and(|arg| arg == "build"))
            {
                result.exit_code = 1;
            }
            calls.push(spec.args);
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
    launch_with_synthetic_apple(
        |_| json!({}),
        json!({"profile":"fixture","command":["/bin/true"]}),
        Some("fixture"),
    )
    .await;
}

/// The node selects no runtime; only `defaults.containerRuntime` names Apple
/// Container, so inventory, admission, storage and dispatch all depend on it.
#[tokio::test]
async fn workflow_default_runtime_launches_on_admitted_apple_container() {
    launch_with_synthetic_apple(
        |cli| json!({"containerRuntime":{"runnerKind":"apple-container","runnerPath":cli}}),
        json!({"image":"synthetic:local","command":["/bin/true"]}),
        None,
    )
    .await;
}

/// Item 4: no `runnerPath` and no host default. The admitted CLI is the runner.
#[tokio::test]
async fn runtime_without_runner_path_launches_on_the_admitted_cli() {
    launch_with_synthetic_apple(
        |_| json!({"containerRuntime":{"runnerKind":"apple-container"}}),
        json!({"image":"synthetic:local","command":["/bin/true"]}),
        None,
    )
    .await;
}

/// Item 2: `container.build` builds once through the admitted CLI, and the
/// built image is what provisioning and dispatch use.
#[tokio::test]
async fn container_build_builds_then_launches_the_content_addressed_image() {
    let calls = launch_with_synthetic_apple(
        |_| json!({"containerRuntime":{"runnerKind":"apple-container"}}),
        json!({"build":{"contextPath":"image"},"command":["/bin/true"]}),
        None,
    )
    .await;
    let builds: Vec<_> = calls
        .iter()
        .filter(|call| call.first().is_some_and(|arg| arg == "build"))
        .collect();
    assert_eq!(builds.len(), 1, "{calls:?}");
    assert!(builds[0][2].starts_with("noko-build:"), "{calls:?}");
    // The launch pins the built tag to the digest the CLI reported for it.
    let pinned = format!("{}@sha256:", builds[0][2]);
    assert!(
        calls
            .iter()
            .filter(|call| call.first().is_some_and(|arg| arg == "run"))
            .any(|call| call.last().is_some_and(|arg| arg.starts_with(&pinned))),
        "{calls:?}"
    );
}

async fn launch_with_synthetic_apple(
    defaults: impl FnOnce(&str) -> serde_json::Value,
    container: serde_json::Value,
    default_profile: Option<&str>,
) -> Vec<Vec<String>> {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    for name in [
        "home",
        "work",
        "app",
        "workflow",
        "libexec",
        "workflow/image",
    ] {
        std::fs::create_dir(root.join(name)).unwrap();
    }
    std::fs::write(root.join("workflow/image/Containerfile"), "FROM scratch\n").unwrap();
    std::fs::create_dir(root.join("libexec/container-plugins")).unwrap();
    let cli = root.join("libexec/container");
    std::fs::copy("/usr/bin/true", &cli).unwrap();
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::set_permissions(root.join("app"), std::fs::Permissions::from_mode(0o700)).unwrap();
    let registry = root.join("app/containers.toml");
    std::fs::write(&registry, format!("[profiles.fixture]\nruntime='apple-container'\nimage='synthetic:local'\nrunnerPath={:?}\n", cli.to_str().unwrap())).unwrap();
    std::fs::set_permissions(registry, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::write(
        root.join("workflow/workflow.json"),
        json!({"id":"fixture","defaults":defaults(cli.to_str().unwrap()),
               "nodeRegistry":[{"id":"n","nodeFile":"node.json"}],
               "steps":[{"id":"s","nodeId":"n"}]})
        .to_string(),
    )
    .unwrap();
    std::fs::write(
        root.join("workflow/node.json"),
        json!({"nodeType":"container","container":container}).to_string(),
    )
    .unwrap();
    let mut extra_toml = format!(
        "[sandbox.apple_container]\nenabled=true\ncli_path={:?}\nallowed_versions=['9.9.9']\ntrust_admin_group=true\n",
        cli.to_str().unwrap()
    );
    if let Some(name) = default_profile {
        extra_toml.push_str(&format!(
            "\n[sandbox.default_container]\nprofile = {:?}\n",
            name
        ));
    }
    let env = crate::composition::execution::resolve::test_support::isolated_config_env(
        &root,
        &extra_toml,
    );
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.join("home"),
        root.join("work"),
        root.join("app"),
        root.join("noko"),
    );
    let store = LocalSessionStore::open(&ctx).unwrap();
    let wf_id = crate::composition::execution::resolve::test_support::register_bundle(
        &store,
        &root.join("workflow"),
    );
    let runner = Arc::new(FakeRunner::default());
    let (execution, name, _) = build_with_actions(
        &ctx,
        LocalExecutionConfig {
            sandbox_policy: None,
            working_dir: ctx.cwd.clone(),
            store,
            artifact_root: ctx.app_root.join("artifacts"),
            scenario: None,
            workflow_ref: WorkflowRef::Registered(wf_id),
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
    let calls = runner.0.lock().unwrap().clone();
    assert!(
        calls
            .iter()
            .any(|args| args.first().is_some_and(|v| v == "run"))
    );
    calls
}
