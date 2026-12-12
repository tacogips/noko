use super::*;
#[test]
fn container_precheck_default_unavailable() {
    let workflow = serde_json::from_value(serde_json::json!({
        "id":"w", "nodes":[{"id":"n", "kind":"agent", "sandbox":{"backend":"container"}}]
    }))
    .unwrap();
    let workflow = noko_workflow::model::WorkflowDefinition::materialize(workflow).unwrap();
    let registry = noko_sandbox::ContainerRegistry::parse_toml("").unwrap();
    assert!(matches!(
        precheck(
            &workflow,
            &registry,
            &ContainerInventory::default(),
            &Default::default(),
            &Default::default(),
            &Default::default()
        ),
        Err(ContainerPrecheckError::Unavailable(_))
    ));
    let plain = serde_json::from_value(serde_json::json!({
        "id":"w", "nodes":[{"id":"n", "kind":"agent"}]
    }))
    .unwrap();
    let plain = noko_workflow::model::WorkflowDefinition::materialize(plain).unwrap();
    assert!(
        precheck(
            &plain,
            &registry,
            &ContainerInventory::default(),
            &Default::default(),
            &Default::default(),
            &Default::default()
        )
        .is_ok()
    );
}

#[derive(Default)]
struct Probes(std::sync::Mutex<Vec<CommandSpec>>);

impl ProcessRunner for Probes {
    fn run<'a>(
        &'a self,
        spec: CommandSpec,
        _: CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<noko_procrun::RunResult, noko_procrun::ProcrunError>,
                > + Send
                + 'a,
        >,
    > {
        self.0.lock().unwrap().push(spec);
        Box::pin(async { Ok(noko_procrun::RunResult::default()) })
    }
}

async fn probed(runtime: &str, extra: &[(&str, &str)]) -> (ContainerInventory, Vec<CommandSpec>) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    std::fs::create_dir(root.join("bin")).unwrap();
    std::fs::write(root.join("bin").join(runtime), "").unwrap();
    let path = root.join("bin").to_string_lossy().into_owned();
    let cfg_path = root.join(".config/noko/config.toml");
    noko_fsafe::ensure_private_dir(cfg_path.parent().unwrap(), &Default::default()).unwrap();
    noko_fsafe::write_private(
        &cfg_path,
        format!("[sandbox.default_container]\nruntime = '{runtime}'\nimage = 'fixture:latest'\n")
            .as_bytes(),
    )
    .unwrap();
    let env = [("PATH", path.as_str())]
        .iter()
        .chain(extra)
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    let ctx = Composition::from_parts(
        Default::default(),
        env,
        root.clone(),
        root.clone(),
        root.join("app"),
        root.join("noko"),
    );
    let store = ContainerRegistryStore::open(&ctx.app_root).unwrap();
    let probes = Probes::default();
    let inventory =
        inventory_with_runner(&ctx, &store, None, CancellationToken::new(), &probes).await;
    (inventory, probes.0.into_inner().unwrap())
}

fn resolves(inventory: &ContainerInventory) -> bool {
    let overrides = noko_sandbox::DefaultContainerOverrides {
        profile: None,
        runtime: Some("docker".into()),
        image: Some("fixture:latest".into()),
    };
    noko_sandbox::ContainerRegistry::parse_toml("")
        .unwrap()
        .resolve(
            &noko_sandbox::ContainerSelection::Default,
            &overrides,
            inventory,
        )
        .is_ok()
}

#[tokio::test]
async fn inventory_probes_never_inherit_the_ambient_engine() {
    let ambient = [("CONTAINER_HOST", "tcp://192.0.2.1:1")];
    for (runtime, extra, engine) in [
        ("docker", &ambient[..], "--host=unix:///var/run/docker.sock"),
        (
            "docker",
            &[
                ("DOCKER_HOST", "unix:///tmp/engine.sock"),
                ("DOCKER_CONTEXT", "elsewhere"),
            ][..],
            "--host=unix:///tmp/engine.sock",
        ),
        ("podman", &[][..], "--remote=false"),
    ] {
        let (_, probes) = probed(runtime, extra).await;
        let [probe] = probes.as_slice() else {
            panic!("one probe for {runtime}: {}", probes.len());
        };
        assert!(!probe.inherit_env);
        assert_eq!(probe.args, [engine, "image", "inspect", "fixture:latest"]);
        assert!(
            probe
                .env
                .iter()
                .all(|(key, _)| matches!(key.as_str(), "HOME" | "PATH" | "XDG_RUNTIME_DIR"))
        );
    }
}

#[tokio::test]
async fn an_unusable_endpoint_is_neither_probed_nor_registered() {
    for (runtime, variable) in [("docker", "DOCKER_HOST"), ("podman", "CONTAINER_HOST")] {
        let (inventory, probes) = probed(runtime, &[(variable, "tcp://192.0.2.1:2375")]).await;
        assert!(probes.is_empty(), "{runtime}");
        assert!(!resolves(&inventory), "{runtime}");
    }
    // A context that cannot be read never falls back to the default engine.
    let (inventory, probes) = probed("docker", &[("DOCKER_CONTEXT", "elsewhere")]).await;
    assert!(probes.is_empty());
    assert!(!resolves(&inventory));
    let (inventory, _) = probed("docker", &[]).await;
    assert!(resolves(&inventory));
}

#[test]
fn an_unusable_endpoint_of_a_default_selection_is_named() {
    let workflow = serde_json::from_value(serde_json::json!({
        "id":"w", "nodes":[{"id":"n", "kind":"command", "sandbox":{"backend":"container"}}]
    }))
    .unwrap();
    let workflow = noko_workflow::model::WorkflowDefinition::materialize(workflow).unwrap();
    let registry = noko_sandbox::ContainerRegistry::parse_toml(
        "default='d'\n[profiles.d]\nruntime='docker'\nimage='fixture:latest'\n",
    )
    .unwrap();
    let env = [("DOCKER_HOST".to_owned(), "tcp://192.0.2.1:2375".to_owned())].into();
    let error = precheck(
        &workflow,
        &registry,
        &ContainerInventory::default(),
        &Default::default(),
        &env,
        &Default::default(),
    )
    .unwrap_err()
    .to_string();
    assert!(
        error.contains("DOCKER_HOST must name a local socket"),
        "{error}"
    );
}

#[test]
fn docker_context_selects_its_endpoint_after_docker_host() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let write = |name: &str, stored: &str, host: &str| {
        let digest: String = ring::digest::digest(&ring::digest::SHA256, name.as_bytes())
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let directory = home.join(".docker/contexts/meta").join(digest);
        std::fs::create_dir_all(&directory).unwrap();
        let metadata = serde_json::json!({"Name":stored,"Endpoints":{"docker":{"Host":host}}});
        std::fs::write(directory.join("meta.json"), metadata.to_string()).unwrap();
    };
    write("local", "local", "unix:///tmp/context.sock");
    write("remote", "remote", "ssh://builder.invalid");
    write("renamed", "other", "unix:///tmp/other.sock");
    let env = |pairs: &[(&str, &str)]| {
        let mut env = noko_sandbox::EnvMap::new();
        env.insert("HOME".into(), home.to_string_lossy().into_owned());
        for (key, value) in pairs {
            env.insert((*key).into(), (*value).into());
        }
        env
    };
    let docker = ContainerRuntime::Docker;
    assert_eq!(
        engine_endpoint(&env(&[("DOCKER_CONTEXT", "local")]), docker).unwrap(),
        Some("unix:///tmp/context.sock".into())
    );
    let moved = home.join(".docker").to_string_lossy().into_owned();
    assert_eq!(
        engine_endpoint(
            &env(&[("DOCKER_CONTEXT", "local"), ("DOCKER_CONFIG", &moved)]),
            docker
        )
        .unwrap(),
        Some("unix:///tmp/context.sock".into())
    );
    assert_eq!(
        engine_endpoint(
            &env(&[
                ("DOCKER_CONTEXT", "remote"),
                ("DOCKER_HOST", "unix:///tmp/host.sock")
            ]),
            docker
        )
        .unwrap(),
        Some("unix:///tmp/host.sock".into())
    );
    for selected in ["default", ""] {
        assert_eq!(
            engine_endpoint(&env(&[("DOCKER_CONTEXT", selected)]), docker).unwrap(),
            Some(noko_sandbox::DEFAULT_DOCKER_ENDPOINT.into())
        );
    }
    // Podman never reads a Docker context.
    assert_eq!(
        engine_endpoint(
            &env(&[("DOCKER_CONTEXT", "remote")]),
            ContainerRuntime::Podman
        )
        .unwrap(),
        None
    );
    for selected in ["remote", "renamed", "absent"] {
        let error = engine_endpoint(&env(&[("DOCKER_CONTEXT", selected)]), docker).unwrap_err();
        assert!(error.starts_with("DOCKER_CONTEXT"), "{selected}: {error}");
    }
}
