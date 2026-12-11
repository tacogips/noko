//! Mocked-runtime tests: no Docker, Podman or Apple Container is required.
use super::*;
use noko_procrun::{ProcrunError, RunResult};
use std::{collections::BTreeSet, future::Future, pin::Pin, sync::Mutex};

#[derive(Default)]
struct Engine {
    calls: Mutex<Vec<Vec<String>>>,
    images: Mutex<BTreeSet<String>>,
    missing: bool,
    broken_build: bool,
}

impl ProcessRunner for Engine {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async move {
            if self.missing {
                return Err(ProcrunError::InvalidCommand("no engine".into()));
            }
            assert!(!spec.inherit_env);
            self.calls.lock().unwrap().push(spec.args.clone());
            let mut result = RunResult::default();
            let engine = spec
                .args
                .iter()
                .take_while(|arg| arg.starts_with("--"))
                .count();
            let args = &spec.args[engine..];
            if args[0] == "image" {
                result.exit_code = i32::from(!self.images.lock().unwrap().contains(&args[2]));
            } else if self.broken_build {
                result.exit_code = 1;
                result.stderr = b"step 2 failed".to_vec();
            } else {
                self.images.lock().unwrap().insert(args[2].clone());
            }
            Ok(result)
        })
    }
}

fn fixture() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("containers/node")).unwrap();
    fs::write(root.join("containers/node/Containerfile"), "FROM scratch\n").unwrap();
    fs::write(root.join("containers/node/app.js"), "1\n").unwrap();
    (temp, root)
}

async fn build(
    root: &Path,
    runtime: ContainerRuntime,
    context: &str,
    engine: &Engine,
) -> Result<BuiltImage, ImageBuildError> {
    build_image(
        ImageBuild {
            runtime,
            runner_path: Path::new("/opt/fixture/engine"),
            root,
            context,
            endpoint: None,
            containerfile: None,
            client_environment: vec![],
        },
        engine,
        CancellationToken::new(),
    )
    .await
}

#[tokio::test]
async fn unchanged_content_is_built_once_and_changes_rebuild() {
    let (_temp, root) = fixture();
    let engine = Engine::default();
    let docker = ContainerRuntime::Docker;
    let first = build(&root, docker, "containers/node", &engine)
        .await
        .unwrap();
    assert!(!first.cached);
    assert!(first.tag.starts_with("noko-build:"));
    let again = build(&root, docker, "containers/node", &engine)
        .await
        .unwrap();
    assert_eq!(
        (again.tag.as_str(), again.cached),
        (first.tag.as_str(), true)
    );
    fs::write(root.join("containers/node/app.js"), "2\n").unwrap();
    let changed = build(&root, docker, "containers/node", &engine)
        .await
        .unwrap();
    assert!(!changed.cached);
    assert_ne!(changed.tag, first.tag);
    let builds: Vec<_> = engine
        .calls
        .lock()
        .unwrap()
        .iter()
        .filter(|call| call.get(1).is_some_and(|argument| argument == "build"))
        .cloned()
        .collect();
    assert_eq!(builds.len(), 2);
    // Both the cache probe and the build address the engine nodes run on.
    assert!(
        engine
            .calls
            .lock()
            .unwrap()
            .iter()
            .all(|call| call[0] == "--host=unix:///var/run/docker.sock")
    );
    assert!(
        builds[0]
            .windows(2)
            .any(|pair| pair == ["--network", "none"])
    );
    assert!(!builds.iter().flatten().any(|argument| argument == "push"));
}

#[tokio::test]
async fn apple_container_builds_with_its_own_tag() {
    let (_temp, root) = fixture();
    let engine = Engine::default();
    let apple = build(
        &root,
        ContainerRuntime::AppleContainer,
        "containers/node",
        &engine,
    )
    .await
    .unwrap();
    let docker = build(&root, ContainerRuntime::Docker, "containers/node", &engine)
        .await
        .unwrap();
    assert_ne!(apple.tag, docker.tag);
    let calls = engine.calls.lock().unwrap();
    assert!(!calls[1].iter().any(|argument| argument == "--network"));
}

#[tokio::test]
async fn missing_runtime_and_failed_builds_are_actionable() {
    let (_temp, root) = fixture();
    let missing = Engine {
        missing: true,
        ..Default::default()
    };
    let error = build(&root, ContainerRuntime::Podman, "containers/node", &missing)
        .await
        .unwrap_err()
        .to_string();
    assert!(error.contains("/opt/fixture/engine"), "{error}");
    assert!(error.contains("runnerPath"), "{error}");
    let broken = Engine {
        broken_build: true,
        ..Default::default()
    };
    let error = build(&root, ContainerRuntime::Podman, "containers/node", &broken)
        .await
        .unwrap_err();
    assert!(error.to_string().contains("step 2 failed"), "{error}");
}

#[tokio::test]
async fn paths_outside_the_workflow_and_links_are_refused() {
    let (_temp, root) = fixture();
    let engine = Engine::default();
    for context in ["..", "/etc", "containers/../..", "", "absent"] {
        let error = build(&root, ContainerRuntime::Docker, context, &engine)
            .await
            .unwrap_err();
        assert!(
            matches!(error, ImageBuildError::Path(_)),
            "{context}: {error}"
        );
    }
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink("/etc/hosts", root.join("containers/node/link")).unwrap();
        let error = build(&root, ContainerRuntime::Docker, "containers/node", &engine)
            .await
            .unwrap_err();
        assert!(matches!(error, ImageBuildError::Entry(_)), "{error}");
    }
    assert!(engine.calls.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_selected_endpoint_addresses_every_probe_and_build() {
    for (runtime, endpoint, selector) in [
        (
            ContainerRuntime::Docker,
            "unix:///tmp/d.sock",
            &["--host=unix:///tmp/d.sock"][..],
        ),
        (
            ContainerRuntime::Podman,
            "unix:///tmp/p.sock",
            &["--remote=true", "--url=unix:///tmp/p.sock"][..],
        ),
    ] {
        let (_temp, root) = fixture();
        let engine = Engine::default();
        build_image(
            ImageBuild {
                runtime,
                runner_path: Path::new("/opt/fixture/engine"),
                root: &root,
                context: "containers/node",
                endpoint: Some(endpoint),
                containerfile: None,
                client_environment: vec![],
            },
            &engine,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        let calls = engine.calls.lock().unwrap();
        assert!(
            calls.iter().any(|call| call[selector.len()] == "build"),
            "{calls:?}"
        );
        assert!(
            calls.iter().all(|call| call.starts_with(
                &selector
                    .iter()
                    .map(|arg| (*arg).to_owned())
                    .collect::<Vec<_>>()
            )),
            "{calls:?}"
        );
    }
}
