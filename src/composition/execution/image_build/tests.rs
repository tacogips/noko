use super::*;

/// No runtime on the host: the failure names the node and what to install.
#[tokio::test]
async fn a_missing_runtime_is_actionable() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: Default::default(),
        home: root.clone(),
        cwd: root.clone(),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let node = noko_workflow::model::NodeId::new("greet").unwrap();
    let payloads: NodePayloads = [(
        node,
        serde_json::json!({"nodeType":"container",
            "container":{"build":{"contextPath":"image"},"command":["/bin/true"]}}),
    )]
    .into();
    let defaults =
        serde_json::from_value(serde_json::json!({"containerRuntime":{"runnerKind":"docker"}}))
            .unwrap();
    let error = prepare(
        &ctx,
        &WorkflowId::new("fixture").unwrap(),
        &defaults,
        &payloads,
        &root,
        &root,
        &mut ContainerInventory::default(),
        &noko_procrun::SystemProcessRunner,
    )
    .await
    .err()
    .unwrap()
    .to_string();
    assert!(error.contains("container node greet"), "{error}");
    assert!(error.contains("no docker runtime is available"), "{error}");
    assert!(error.contains("runnerPath"), "{error}");
}

struct CachedImage;

impl ProcessRunner for CachedImage {
    fn run<'a>(
        &'a self,
        _: noko_procrun::CommandSpec,
        _: CancellationToken,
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

/// An inventory without an endpoint receives the one the build used.
#[tokio::test]
async fn a_build_records_its_endpoint_for_the_run() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::create_dir(root.join("image")).unwrap();
    std::fs::write(root.join("image/Containerfile"), "FROM scratch\n").unwrap();
    std::fs::write(root.join("docker"), "").unwrap();
    let endpoint = "unix:///tmp/nk-selected.sock";
    let ctx = Composition {
        parity_overrides: Default::default(),
        env: [("DOCKER_HOST".to_owned(), endpoint.to_owned())].into(),
        home: root.clone(),
        cwd: root.clone(),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let payloads: NodePayloads = [(
        noko_workflow::model::NodeId::new("greet").unwrap(),
        serde_json::json!({"nodeType":"container", "container":{"runtime":"docker",
            "runnerPath":root.join("docker"), "build":{"contextPath":"image"},
            "command":["/bin/true"]}}),
    )]
    .into();
    let mut inventory = ContainerInventory::default();
    prepare(
        &ctx,
        &WorkflowId::new("fixture").unwrap(),
        &Default::default(),
        &payloads,
        &root,
        &root,
        &mut inventory,
        &CachedImage,
    )
    .await
    .unwrap();
    assert_eq!(inventory.endpoint(ContainerRuntime::Docker), Some(endpoint));
}

/// Records each probe and answers with a fixed exit code.
struct Probe {
    exit_code: i32,
    seen: std::sync::Mutex<Vec<noko_procrun::CommandSpec>>,
}

impl Probe {
    fn new(exit_code: i32) -> Self {
        Self {
            exit_code,
            seen: Default::default(),
        }
    }
}

impl ProcessRunner for Probe {
    fn run<'a>(
        &'a self,
        spec: noko_procrun::CommandSpec,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        self.seen.lock().unwrap().push(spec);
        Box::pin(async {
            Ok(noko_procrun::RunResult {
                exit_code: self.exit_code,
                ..Default::default()
            })
        })
    }
}

async fn explicit(
    runtime: &str,
    env: &[(&str, &str)],
    probe: &Probe,
    refusal: fn(ContainerRuntime) -> Option<String>,
) -> (Result<(), String>, ContainerInventory, std::path::PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let engine = root.join(runtime);
    std::fs::write(&engine, "").unwrap();
    let mut env: noko_sandbox::EnvMap = env
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    env.insert("PATH".into(), root.display().to_string());
    let ctx = Composition {
        parity_overrides: Default::default(),
        env,
        home: root.clone(),
        cwd: root.clone(),
        app_root: root.join("app"),
        executable: root.join("noko"),
    };
    let payloads: NodePayloads = [(
        noko_workflow::model::NodeId::new("greet").unwrap(),
        serde_json::json!({"nodeType":"container", "container":{"runtime":runtime,
            "image":"fixture:local", "command":["/bin/true"]}}),
    )]
    .into();
    let mut inventory = ContainerInventory::default();
    let result = explicit_images(
        &ctx,
        &Default::default(),
        &payloads,
        &mut inventory,
        probe,
        refusal,
    )
    .await
    .map_err(|error| error.to_string());
    (result, inventory, engine)
}

/// Explicit images are probed on, and recorded with, the selected engine.
#[tokio::test]
async fn explicit_docker_and_podman_images_use_the_selected_engine() {
    const SOCKET: &str = "unix:///tmp/nk-selected.sock";
    let host = "--host=unix:///tmp/nk-selected.sock".to_owned();
    let url = "--url=unix:///tmp/nk-selected.sock".to_owned();
    for (runtime, kind, variable, selected) in [
        (
            "docker",
            ContainerRuntime::Docker,
            "DOCKER_HOST",
            vec![host],
        ),
        (
            "podman",
            ContainerRuntime::Podman,
            "CONTAINER_HOST",
            vec!["--remote=true".to_owned(), url],
        ),
    ] {
        let probe = Probe::new(0);
        // `|_| None` stands for the Linux host, where neither engine is refused.
        let (result, inventory, engine) =
            explicit(runtime, &[(variable, SOCKET)], &probe, |_| None).await;
        result.unwrap();
        assert_eq!(inventory.endpoint(kind), Some(SOCKET), "{runtime}");
        let seen = probe.seen.lock().unwrap();
        let [spec] = seen.as_slice() else {
            panic!("one probe")
        };
        let mut expected = selected;
        expected.extend(["image", "inspect", "--", "fixture:local"].map(str::to_owned));
        assert_eq!(spec.args, expected, "{runtime}");
        assert!(!spec.inherit_env);
        let names: Vec<_> = spec.env.iter().map(|(name, _)| name.as_str()).collect();
        assert_eq!(names, ["PATH"], "{runtime}");
        let target = inventory.build_target(kind, &engine).unwrap();
        assert_eq!(target.runner_path(), engine);
    }
    let probe = Probe::new(0);
    let (result, inventory, _) = explicit("podman", &[], &probe, |_| None).await;
    result.unwrap();
    assert_eq!(inventory.endpoint(ContainerRuntime::Podman), None);
    assert_eq!(probe.seen.lock().unwrap()[0].args[0], "--remote=false");
}

#[tokio::test]
async fn an_absent_explicit_image_names_the_engine_selection() {
    for (runtime, selector) in [
        ("docker", "set DOCKER_HOST or DOCKER_CONTEXT"),
        ("podman", "set CONTAINER_HOST"),
    ] {
        let probe = Probe::new(1);
        let (result, _, _) = explicit(runtime, &[], &probe, |_| None).await;
        let error = result.unwrap_err();
        assert!(error.contains("container node greet"), "{error}");
        assert!(
            error.contains(&format!("not available on the selected {runtime} engine")),
            "{error}"
        );
        assert!(error.contains(selector), "{error}");
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn podman_on_macos_is_refused_without_a_probe() {
    let probe = Probe::new(0);
    let (result, _, _) = explicit("podman", &[], &probe, container::platform_refusal).await;
    let error = result.unwrap_err();
    assert!(
        error.contains("podman cannot run container nodes on macOS"),
        "{error}"
    );
    assert!(probe.seen.lock().unwrap().is_empty());
}
