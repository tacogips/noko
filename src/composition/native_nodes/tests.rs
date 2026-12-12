use super::*;
use noko_procrun::{ProcrunError, RunResult};
use noko_sandbox::ContainerRuntime;
use serde_json::json;
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct FakeRunner;
impl ProcessRunner for FakeRunner {
    fn run<'a>(
        &'a self,
        _: CommandSpec,
        _: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>> {
        Box::pin(async { Err(ProcrunError::InvalidCommand("unexpected invocation".into())) })
    }
}
struct Fixture {
    _dir: tempfile::TempDir,
    definition: WorkflowDefinition,
    payloads: NodePayloads,
    inventory: ContainerInventory,
    registry: ContainerRegistry,
    default_container: noko_sandbox::DefaultContainerOverrides,
    env: EnvMap,
    host: HostPaths,
    pool: Arc<AdmissionPool>,
}
impl Fixture {
    fn new(kind: &str, payload: Value, selection: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let definition = WorkflowDefinition::materialize(
            serde_json::from_value(json!({"id":"w", "nodes":[{"id":"n", "kind":kind}]})).unwrap(),
        )
        .unwrap();
        let payloads = [(NodeId::new("n").unwrap(), payload)].into();
        let mut inventory = ContainerInventory::default();
        inventory
            .register(
                ContainerRuntime::Docker,
                "/usr/bin/docker".into(),
                ["fixture:latest".into()],
            )
            .unwrap();
        let registry = ContainerRegistry::parse_toml(if selection { "default='fixture'\n[profiles.fixture]\nruntime='docker'\nimage='fixture:latest'\nrunnerPath='/usr/bin/docker'\n" } else { "" }).unwrap();
        let host = HostPaths {
            app_root: dir.path().into(),
            owner_home: dir.path().into(),
            state_dir: dir.path().join("state"),
        };
        std::fs::create_dir(&host.state_dir).unwrap();
        let pool = Arc::new(
            AdmissionPool::new(
                &dir.path().join("pool"),
                1,
                Duration::from_secs(1),
                Duration::ZERO,
            )
            .unwrap(),
        );
        Self {
            _dir: dir,
            definition,
            payloads,
            inventory,
            registry,
            default_container: Default::default(),
            env: EnvMap::new(),
            host,
            pool,
        }
    }
    fn inputs(&self) -> NativeNodeInputs<'_> {
        NativeNodeInputs {
            definition: &self.definition,
            payloads: &self.payloads,
            inventory: &self.inventory,
            registry: &self.registry,
            default_container: &self.default_container,
            env: &self.env,
            host: &self.host,
            pool: self.pool.clone(),
            clock: Arc::new(noko_clock::SystemClock),
            identity: "fixture",
        }
    }
    fn build(&self) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
        provision_with_runner(
            self.inputs(),
            Arc::new(FakeRunner),
            true,
            Arc::new(NativeLifecycle::default()),
        )
    }
}
fn payload() -> Value {
    json!({"nodeType":"container", "container":{"runtime":"default", "command":["/bin/echo", "hello"]}})
}
#[test]
fn native_nodes_provisions_container_node_from_registry_default() {
    let f = Fixture::new("container", payload(), true);
    let map = f.build().unwrap();
    let config = &map[&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("w").unwrap(),
        node: NodeId::new("n").unwrap(),
    }];
    assert_eq!(config.container.as_ref().unwrap().image(), "fixture:latest");
    assert_eq!((config.command)().args, ["hello"]);
}
#[test]
fn native_nodes_without_selection_is_container_guard() {
    let f = Fixture::new("container", payload(), false);
    assert!(matches!(f.build(), Err(NativeNodeError::ContainerGuard)));
}
#[test]
fn native_nodes_network_denied_by_default() {
    let f = Fixture::new("container", payload(), true);
    assert_eq!(
        f.build().unwrap().values().next().unwrap().policy.network,
        NetworkPolicy::Denied
    );
}

#[test]
fn native_nodes_provisions_command_with_container_backend() {
    let f = Fixture::new(
        "command",
        json!({"nodeType":"command", "command":{"executable":"/bin/echo", "arguments":["hello"]}, "sandbox":{"backend":"container", "container":"default"}}),
        true,
    );
    let nodes = f.build().unwrap();
    let config = &nodes[&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("w").unwrap(),
        node: NodeId::new("n").unwrap(),
    }];
    let command = (config.command)();
    assert_eq!(command.path, std::path::Path::new("/bin/echo"));
    assert_eq!(command.args, ["hello"]);
    assert!(!command.inherit_env);
    assert_eq!(config.container.as_ref().unwrap().image(), "fixture:latest");
}

#[test]
fn native_nodes_clamps_timeout_and_rejects_zero() {
    let mut long = payload();
    long["timeoutMs"] = json!(300_001);
    let f = Fixture::new("container", long, true);
    assert_eq!(
        f.build().unwrap().values().next().unwrap().timeout,
        Duration::from_secs(300)
    );

    let mut zero = payload();
    zero["timeoutMs"] = json!(0);
    let f = Fixture::new("container", zero, true);
    assert!(matches!(f.build(), Err(NativeNodeError::InvalidPayload)));
}

fn provision_unaided(
    f: &Fixture,
) -> Result<BTreeMap<NativeNodeKey, NativeHostConfig>, NativeNodeError> {
    provision_with_runner(
        f.inputs(),
        Arc::new(FakeRunner),
        false,
        Arc::new(NativeLifecycle::default()),
    )
}

#[test]
fn native_nodes_rejects_unadmitted_engine() {
    let mut f = Fixture::new("container", payload(), true);
    f.inventory
        .register(
            ContainerRuntime::Podman,
            "/usr/bin/podman".into(),
            ["fixture:latest".into()],
        )
        .unwrap();
    f.registry = ContainerRegistry::parse_toml("default='fixture'\n[profiles.fixture]\nruntime='podman'\nimage='fixture:latest'\nrunnerPath='/usr/bin/podman'\n").unwrap();
    let result = provision_unaided(&f);
    if cfg!(target_os = "macos") {
        // A profile-selected Podman is refused with the platform reason.
        assert!(matches!(
            result,
            Err(NativeNodeError::ContainerRuntime(message))
                if message.contains("podman cannot run container nodes on macOS")
        ));
    } else {
        assert!(matches!(result, Err(NativeNodeError::ContainerGuard)));
    }
}

/// Default and profile selections, and container-backed commands, name an
/// unusable endpoint just as an explicit runtime does.
#[test]
fn every_docker_selection_rejects_a_remote_endpoint() {
    let command = json!({"nodeType":"command", "command":{"executable":"/bin/echo"},
        "sandbox":{"backend":"container", "container":"default"}});
    let profile =
        json!({"nodeType":"container", "container":{"profile":"fixture", "command":["/bin/echo"]}});
    for (kind, node, selection, runtime_env) in [
        ("container", payload(), true, false),
        ("container", payload(), false, true),
        ("container", profile, true, false),
        ("command", command, true, false),
    ] {
        let mut f = Fixture::new(kind, node, selection);
        // An unusable endpoint leaves no inventory behind.
        f.inventory = ContainerInventory::default();
        f.env
            .insert("DOCKER_HOST".into(), "tcp://192.0.2.1:2375".into());
        if runtime_env {
            f.default_container.runtime = Some("docker".into());
        }
        match f.build() {
            Err(NativeNodeError::ContainerRuntime(message)) => {
                assert!(
                    message.contains("DOCKER_HOST must name a local socket"),
                    "{message}"
                );
            }
            other => panic!("expected an endpoint diagnostic: {:?}", other.err()),
        }
    }
}

/// Docker is admitted on macOS without any test seam, and the Riela fields
/// reach the provisioned limits, network policy and target.
#[cfg(target_os = "macos")]
#[test]
fn selected_docker_is_admitted_on_macos_with_riela_fields() {
    let node = json!({"nodeType":"container", "container":{"runtime":"docker",
        "image":"fixture:latest", "entrypoint":["node"], "argsTemplate":["{{workflowInput.name}}"],
        "workingDirectory":"/app", "networkPolicy":"disabled",
        "workspace":{"mode":"ephemeral"}, "resources":{"memoryMaxMb":256,"pidsMax":64}}});
    let f = Fixture::new("container", node, false);
    let nodes = provision_unaided(&f).unwrap();
    let config = nodes.values().next().unwrap();
    assert_eq!(config.container_limits.memory_mib, 256);
    assert_eq!(config.container_limits.pids, 64);
    assert_eq!(config.policy.network, NetworkPolicy::Denied);
    let guest = config.container.as_ref().unwrap().guest();
    assert_eq!(guest.working_dir.as_deref(), Some("/app"));
    assert_eq!(guest.scratch.as_deref(), Some("/workspace"));
    assert_eq!((config.command)().path, std::path::Path::new("node"));
}

#[test]
fn unsupported_container_fields_and_templated_executables_are_actionable() {
    for (field, value, expected) in [
        (
            "networkPolicy",
            json!("egress-allowed"),
            "container.networkPolicy",
        ),
        (
            "resources",
            json!({"cpuMax":64}),
            "container.resources.cpuMax",
        ),
        ("command", json!(["{{input.tool}}"]), "cannot be a template"),
    ] {
        let mut node = payload();
        node["container"][field] = value;
        let f = Fixture::new("container", node, true);
        match f.build() {
            Err(NativeNodeError::ContainerRuntime(message)) => {
                assert!(message.contains(expected), "{message}");
            }
            other => panic!("expected a diagnostic for {field}: {:?}", other.err()),
        }
    }
}

#[test]
fn native_nodes_policy_and_redactor_are_restricted() {
    let mut f = Fixture::new("container", payload(), true);
    f.env
        .insert("FIXTURE_SECRET".into(), "synthetic-secret-value".into());
    let nodes = f.build().unwrap();
    let config = &nodes[&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("w").unwrap(),
        node: NodeId::new("n").unwrap(),
    }];
    assert_eq!(config.policy.working_dir, f.host.state_dir);
    assert!(config.policy.read_paths.is_empty());
    assert!(config.policy.write_paths.is_empty());
    assert!(config.policy.credential_paths.is_empty());
    assert_eq!(config.policy.network, NetworkPolicy::Denied);
    assert_eq!(config.weight, 1);
    assert!(
        !config
            .redactor
            .redact_str("synthetic-secret-value")
            .contains("synthetic-secret-value")
    );
}
#[test]
fn native_nodes_catalog_same_node_in_distinct_workflows() {
    let a = Fixture::new("container", payload(), true);
    let mut b = Fixture::new("container", payload(), true);
    b.definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"other", "nodes":[{"id":"n", "kind":"container"}]}))
            .unwrap(),
    )
    .unwrap();
    let map = provision_catalog_with([a.inputs(), b.inputs()], |i, lifecycle| {
        provision_with_runner(i, Arc::new(FakeRunner), true, lifecycle)
    })
    .unwrap();
    assert_eq!(map.len(), 2);
    assert!(map.contains_key(&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("w").unwrap(),
        node: NodeId::new("n").unwrap()
    }));
    assert!(map.contains_key(&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("other").unwrap(),
        node: NodeId::new("n").unwrap()
    }));
    use noko_graphql::execution::NativeHost;
    let host = noko_server::builtin_execution::ServerNativeHost::from_qualified_host_config(
        map,
        a.inventory.clone(),
        a.default_container.clone(),
    );
    let node = NodeId::new("n").unwrap();
    let first = NativeHost::inputs_for_workflow(
        &host,
        &noko_workflow::model::WorkflowId::new("w").unwrap(),
        &node,
    )
    .unwrap();
    let second = NativeHost::inputs_for_workflow(
        &host,
        &noko_workflow::model::WorkflowId::new("other").unwrap(),
        &node,
    )
    .unwrap();
    assert_eq!(first.config.host.state_dir, a.host.state_dir);
    assert_eq!(second.config.host.state_dir, b.host.state_dir);
    assert!(host.inputs(&node).is_err());
}

#[test]
fn native_nodes_catalog_rejects_duplicate_workflow_node_key() {
    let a = Fixture::new("container", payload(), true);
    let b = Fixture::new("container", payload(), true);
    assert!(matches!(
        provision_catalog_with([a.inputs(), b.inputs()], |i, lifecycle| {
            provision_with_runner(i, Arc::new(FakeRunner), true, lifecycle)
        }),
        Err(NativeNodeError::InvalidPayload)
    ));
}

#[test]
fn native_nodes_duplicate_within_workflow_fails_validation() {
    let authored = serde_json::from_value(json!({
        "id": "w",
        "nodes": [
            {"id": "n", "kind": "container"},
            {"id": "n", "kind": "container"}
        ]
    }))
    .unwrap();
    let definition = WorkflowDefinition::materialize(authored).unwrap();
    let issues =
        noko_workflow::validate::validate_materialized_stall_policies(&definition).unwrap_err();
    assert!(
        issues
            .iter()
            .any(|issue| issue.message == "duplicate node id")
    );
}

#[test]
fn native_nodes_rejects_invalid_command_payload() {
    let f = Fixture::new(
        "container",
        json!({"nodeType":"container", "container":{"runtime":"default", "command":["/bin/echo", "bad\u{0}argument"]}}),
        true,
    );
    assert!(matches!(f.build(), Err(NativeNodeError::InvalidPayload)));
}
#[test]
fn native_nodes_ignores_non_container_nodes() {
    let f = Fixture::new("agent", json!({"nodeType":"agent"}), true);
    assert!(f.build().unwrap().is_empty());
}

#[test]
fn native_nodes_rejects_container_request_on_ineligible_node() {
    let f = Fixture::new("agent", payload(), true);
    assert!(matches!(f.build(), Err(NativeNodeError::InvalidPayload)));
}

#[test]
fn native_nodes_catalog_shares_lifecycle() {
    let a = Fixture::new("container", payload(), true);
    let mut b = Fixture::new("container", payload(), true);
    b.definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"other", "nodes":[{"id":"other", "kind":"container"}]}))
            .unwrap(),
    )
    .unwrap();
    b.payloads = [(NodeId::new("other").unwrap(), payload())].into();
    let map = provision_catalog_with([a.inputs(), b.inputs()], |i, lifecycle| {
        provision_with_runner(i, Arc::new(FakeRunner), true, lifecycle)
    })
    .unwrap();
    let mut configs = map.values();
    assert!(Arc::ptr_eq(
        &configs.next().unwrap().lifecycle,
        &configs.next().unwrap().lifecycle
    ));
}

#[test]
fn native_nodes_catalog_omits_bad_workflow_and_keeps_good_workflow() {
    let bad = Fixture::new("container", payload(), false);
    let mut good = Fixture::new("container", payload(), true);
    good.definition = WorkflowDefinition::materialize(
        serde_json::from_value(json!({"id":"good", "nodes":[{"id":"good", "kind":"container"}]}))
            .unwrap(),
    )
    .unwrap();
    good.payloads = [(NodeId::new("good").unwrap(), payload())].into();
    let nodes = provision_catalog_with([bad.inputs(), good.inputs()], |input, lifecycle| {
        provision_with_runner(input, Arc::new(FakeRunner), true, lifecycle)
    })
    .unwrap();
    assert_eq!(nodes.len(), 1);
    assert!(nodes.contains_key(&NativeNodeKey {
        workflow: noko_workflow::model::WorkflowId::new("good").unwrap(),
        node: NodeId::new("good").unwrap()
    }));
}

#[test]
fn workflow_container_runtime_default_fails_with_an_actionable_message() {
    let image = json!({"nodeType":"container", "container":{"image":"fixture:latest", "command":["/bin/echo"]}});
    let build = json!({"nodeType":"container", "container":{"build":{"contextPath":"c"}, "entrypoint":["/bin/echo"]}});
    for (setting, node, expected) in [
        (
            json!({"runnerKind":"nerdctl"}),
            image.clone(),
            "runnerKind nerdctl is not supported",
        ),
        (
            json!({"runnerKind":"podman"}),
            image,
            if cfg!(target_os = "macos") {
                "podman cannot run container nodes on macOS"
            } else {
                "runnerKind podman cannot be honored"
            },
        ),
        (
            json!({"runnerKind":"docker"}),
            build,
            "container.build is not supported",
        ),
    ] {
        let mut f = Fixture::new("container", node, false);
        let mut authored = f.definition.authored().clone();
        authored
            .defaults
            .attributes
            .insert("containerRuntime".into(), setting);
        f.definition = WorkflowDefinition::materialize(authored).unwrap();
        match f.build() {
            Err(NativeNodeError::ContainerRuntime(message)) => {
                assert!(message.contains(expected), "{message}");
            }
            other => panic!("expected a container runtime diagnostic: {:?}", other.err()),
        }
    }
}
