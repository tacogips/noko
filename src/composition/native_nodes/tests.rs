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
            env: &self.env,
            host: &self.host,
            pool: self.pool.clone(),
            clock: Arc::new(noko_clock::SystemClock),
            identity: "fixture",
            #[cfg(target_os = "linux")]
            linux_broker_nodes: BTreeSet::new(),
        }
    }
    fn build(&self) -> Result<BTreeMap<NodeId, NativeHostConfig>, NativeNodeError> {
        provision_with_runner(
            self.inputs(),
            Arc::new(FakeRunner),
            true,
            &BTreeSet::new(),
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
    let config = &map[&NodeId::new("n").unwrap()];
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
    let config = &nodes[&NodeId::new("n").unwrap()];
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

#[test]
fn native_nodes_rejects_unadmitted_engine() {
    let f = Fixture::new("container", payload(), true);
    assert!(matches!(
        provision_with_runner(
            f.inputs(),
            Arc::new(FakeRunner),
            false,
            &BTreeSet::new(),
            Arc::new(NativeLifecycle::default())
        ),
        Err(NativeNodeError::ContainerGuard)
    ));
}

#[test]
fn native_nodes_policy_and_redactor_are_restricted() {
    let mut f = Fixture::new("container", payload(), true);
    f.env
        .insert("FIXTURE_SECRET".into(), "synthetic-secret-value".into());
    let nodes = f.build().unwrap();
    let config = &nodes[&NodeId::new("n").unwrap()];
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
fn native_nodes_catalog_collision_excluded() {
    let a = Fixture::new("container", payload(), true);
    let b = Fixture::new("container", payload(), false);
    let map = provision_catalog_with([a.inputs(), b.inputs()], |i, excluded, lifecycle| {
        provision_with_runner(i, Arc::new(FakeRunner), true, excluded, lifecycle)
    })
    .unwrap();
    assert!(map.is_empty());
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
    let map = provision_catalog_with([a.inputs(), b.inputs()], |i, excluded, lifecycle| {
        provision_with_runner(i, Arc::new(FakeRunner), true, excluded, lifecycle)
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
    let nodes = provision_catalog_with(
        [bad.inputs(), good.inputs()],
        |input, excluded, lifecycle| {
            provision_with_runner(input, Arc::new(FakeRunner), true, excluded, lifecycle)
        },
    )
    .unwrap();
    assert_eq!(nodes.len(), 1);
    assert!(nodes.contains_key(&NodeId::new("good").unwrap()));
}
