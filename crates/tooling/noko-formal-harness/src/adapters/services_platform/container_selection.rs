use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_sandbox::{
    ContainerInventory, ContainerRegistry, ContainerRuntime, ContainerSelection, ContainerTarget,
    EnvMap,
};
use serde_json::{Value, json};

const fn hook(item: &'static str, why: &'static str) -> AdapterKind {
    AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "noko-sandbox",
        item,
        why,
    })
}
const fn helper(covered_by: &'static str) -> AdapterKind {
    AdapterKind::Exempt(Exemption::ModelHelper { covered_by })
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "Registry.defaultTarget",
        kind: helper("resolve"),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "selectDefault",
        kind: helper("resolve"),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "selectTarget",
        kind: helper("resolve"),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "resolve",
        kind: AdapterKind::Relational {
            call: resolve,
            relation: inventory_runner_relation,
            why: "Lean requires an exact available target; Rust chooses the sole inventory runner when a runtime switch or runner-less default profile leaves the runner unspecified. Abstract runner names are mapped to absolute paths and reversed on output.",
        },
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "resolveContainerMode",
        // Lean delegates to resolve with the default selection when omitted.
        kind: helper("resolve"),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "selectAppleArtifacts",
        kind: hook(
            "noko_sandbox::container::ContainerInventory::bind_apple_artifacts",
            "noko_sandbox::container::ContainerInventory::bind_apple_artifacts verifies pinned runner and image artifacts and real file identities; extracting the model decision requires separating verification facts from filesystem-backed artifact binding.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "Target.apply",
        kind: helper("resolve"),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayReleaseAppleCustody",
        kind: hook(
            "noko_sandbox::apple_lifecycle::AppleHelperLifecycle::into_custody",
            "noko_sandbox::apple_lifecycle::AppleHelperLifecycle::into_custody uses state set by settle, which performs transport operations; extracting a modeled release transition requires separating settlement effects from lifecycle state.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "provesPodmanRoot",
        kind: hook(
            "mount_broker::podman_authority::PodmanStorageAuthority::verify_engine_info",
            "mount_broker::podman_authority::PodmanStorageAuthority::verify_engine_info and mount_broker::executor::DockerEngine::preflight_podman check engine responses against pinned authority; a model-only evidence predicate requires separating engine and filesystem effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayRemoveReopenedPodman",
        kind: hook(
            "mount_broker::executor::podman::DockerEngine::reconcile_podman_removal",
            "mount_broker::executor::podman::DockerEngine::reconcile_podman_removal combines evidence checks with engine requests and durable storage; extracting the model decision requires separating those effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayRemoveColdPodman",
        kind: hook(
            "mount_broker::executor::podman::DockerEngine::reconcile_cold_podman_removal",
            "mount_broker::executor::podman::DockerEngine::reconcile_cold_podman_removal combines evidence checks with engine requests and durable storage; extracting the model decision requires separating those effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "admitsApple",
        kind: hook(
            "noko_sandbox::container_run::apple::launch::run",
            "noko_sandbox::container_run::apple::launch::run and apple_artifacts::AppleArtifactSet::verify combine artifact, mount and launch constraints with real I/O. Public container_runtime_admitted checks runtime and host only, not the model’s nine security facts; a full pure decision requires separating those checks from effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "confirmsBrokerShutdown",
        kind: hook(
            "mount_broker::custody::retirement::Custody::{reconcile_engine_removal,reconcile_orphan_stages}",
            "mount_broker::custody::retirement::Custody::{reconcile_engine_removal,reconcile_orphan_stages} and mount_broker::executor::podman::DockerEngine::prove_podman_cleanup_absent combine journal, engine and pinned filesystem operations. A pure combined evidence decision requires separating those effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayUnregisterApple",
        kind: hook(
            "noko_sandbox::apple_lifecycle::AppleHelperLifecycle::settle",
            "noko_sandbox::apple_lifecycle::AppleHelperLifecycle::settle interleaves stop, shutdown, unregister and absence checks with transport calls; a modeled transition requires separating those effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayAdoptLostPodmanCreate",
        kind: hook(
            "mount_broker::custody::lost_create::podman::reconcile_lost_podman_with",
            "mount_broker::custody::lost_create::podman::reconcile_lost_podman_with and Custody::reconcile_lost_create reconcile persisted custody and engine state; isolating the model transition requires separating these effects.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "mayRetireOrphanStage",
        kind: hook(
            "mount_broker::custody::retirement::Custody::reconcile_orphan_stages",
            "mount_broker::custody::retirement::Custody::reconcile_orphan_stages checks journal and stage roots and retires resources; exposing a pure decision requires separating those reads and mutations.",
        ),
    },
    AdapterEntry {
        module: "Services.ContainerSelection",
        function: "provesReopenedPodmanAbsence",
        kind: hook(
            "mount_broker::executor::podman::DockerEngine::prove_podman_cleanup_absent",
            "mount_broker::executor::podman::DockerEngine::prove_podman_cleanup_absent and mount_broker::podman_authority::PodmanStorageAuthority::verify_cleanup_paths_absent query engine and filesystem state; a pure evidence predicate requires separating those reads.",
        ),
    },
];
fn inventory_runner_relation(args: &Value, actual: &Value, expected: &Value) -> bool {
    if expected == actual {
        return true;
    }
    // With an unspecified profile runner, Rust resolves the sole inventory
    // runner, while Lean checks the runner-less target for exact membership.
    let profile = &args["registry"]["profiles"][0]["target"];
    if expected.is_null()
        && args["selection"]["kind"] == "default"
        && args["registry"]["registeredDefault"]["kind"] == "profile"
        && args["env"]["profile"].is_null()
        && args["env"]["runtime"].is_null()
        && args["env"]["image"].is_null()
        && profile["runnerPath"].is_null()
        && profile["runtime"] == actual["runtime"]
        && profile["image"] == actual["image"]
        && args["available"]
            .as_array()
            .is_some_and(|a| a.len() == 1 && a[0] == *actual)
    {
        return true;
    }
    // A runtime switch discards the stored runner. Lean filters the target with
    // no runner by exact equality; Rust selects the only available runner.
    expected.is_null()
        && actual.is_object()
        && args["selection"]["kind"] == "default"
        && args["env"]["profile"].is_null()
        && args["env"]["runtime"].is_object()
        && args["env"]["runtime"] != args["registry"]["profiles"][0]["target"]["runtime"]
        && args["env"]["image"].is_string()
        && actual["runtime"] == args["env"]["runtime"]
        && actual["image"] == args["env"]["image"]
        && args["available"]
            .as_array()
            .is_some_and(|a| a.len() == 1 && a[0] == *actual)
}
fn field<'a>(v: &'a Value, name: &str) -> Result<&'a str, AdapterError> {
    v[name]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(name.into()))
}
fn target(v: &Value) -> Result<(ContainerRuntime, &str, Option<&str>), AdapterError> {
    let runtime = match field(&v["runtime"], "kind")? {
        "docker" => ContainerRuntime::Docker,
        "podman" => ContainerRuntime::Podman,
        "appleContainer" => ContainerRuntime::AppleContainer,
        _ => return Err(AdapterError::Domain("unknown runtime".into())),
    };
    Ok((runtime, field(v, "image")?, v["runnerPath"].as_str()))
}
fn path(runner: &str) -> String {
    if runner.starts_with('/') {
        runner.to_owned()
    } else {
        format!("/{runner}")
    }
}
fn registration(runtime: ContainerRuntime, image: &str, runner: Option<&str>) -> String {
    let runtime_name = match runtime {
        ContainerRuntime::Docker => "docker",
        ContainerRuntime::Podman => "podman",
        ContainerRuntime::AppleContainer => "apple-container",
    };
    let runner = runner
        .map(|p| format!("runnerPath = {:?}\n", path(p)))
        .unwrap_or_default();
    format!("runtime = {runtime_name:?}\nimage = {image:?}\n{runner}")
}
fn resolve(args: &Value) -> Result<Value, AdapterError> {
    let profiles = args["registry"]["profiles"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("profiles".into()))?;
    let mut toml = String::new();
    let default = &args["registry"]["registeredDefault"];
    match field(default, "kind")? {
        "profile" => toml.push_str(&format!(
            "default = {:?}\n",
            field(&default["fields"], "name")?
        )),
        "target" => {
            let (runtime, image, runner) = target(&default["fields"]["target"])?;
            toml.push_str(&format!(
                "[default]\n{}",
                registration(runtime, image, runner)
            ));
        }
        _ => {
            return Err(AdapterError::Domain(
                "unsupported registered default".into(),
            ));
        }
    }
    for profile in profiles {
        let name = field(profile, "name")?;
        if !name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        {
            return Err(AdapterError::Domain("unsupported profile name".into()));
        }
        let (runtime, image, runner) = target(&profile["target"])?;
        toml.push_str(&format!(
            "[profiles.{name}]\n{}",
            registration(runtime, image, runner)
        ));
    }
    let registry =
        ContainerRegistry::parse_toml(&toml).map_err(|e| AdapterError::Domain(e.to_string()))?;
    let selection = &args["selection"];
    let selected = match field(selection, "kind")? {
        "default" => ContainerSelection::Default,
        "concrete" => {
            let (runtime, image, runner) = target(&selection["fields"]["target"])?;
            ContainerSelection::Concrete(ContainerTarget::Runtime {
                runtime,
                image: Some(image.to_owned()),
                runner_path: runner.map(|p| path(p).into()),
            })
        }
        "profile" => {
            let fields = &selection["fields"];
            let overrides = &fields["overrides"];
            ContainerSelection::Concrete(ContainerTarget::Profile {
                name: field(fields, "name")?.into(),
                image: overrides["image"].as_str().map(str::to_owned),
                runner_path: overrides["runnerPath"].as_str().map(|p| path(p).into()),
            })
        }
        _ => return Err(AdapterError::Domain("unknown selection".into())),
    };
    let env = &args["env"];
    if env.is_null() && matches!(selected, ContainerSelection::Default) {
        return Ok(Value::Null);
    }
    let mut environment = EnvMap::new();
    if let Some(s) = env["profile"].as_str() {
        environment.insert("NOKO_DEFAULT_CONTAINER_PROFILE".into(), s.into());
    }
    if let Some(s) = env["image"].as_str() {
        environment.insert("NOKO_DEFAULT_CONTAINER_IMAGE".into(), s.into());
    }
    if let Some(s) = env["runtime"]["kind"].as_str() {
        environment.insert(
            "NOKO_DEFAULT_CONTAINER_RUNTIME".into(),
            if s == "appleContainer" {
                "apple-container"
            } else {
                s
            }
            .into(),
        );
    }
    let available = args["available"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("available".into()))?;
    let mut inventory = ContainerInventory::default();
    for t in available {
        let (r, i, p) = target(t)?;
        let p = p.ok_or_else(|| AdapterError::Domain("inventory runner required".into()))?;
        inventory
            .register(r, path(p).into(), [i.to_owned()])
            .map_err(|e| AdapterError::Domain(e.to_string()))?;
    }
    let result = match registry.resolve(&selected, &environment, &inventory) {
        Ok(value) => value,
        Err(_) => return Ok(Value::Null),
    };
    let resolved_runner = result
        .runner_path()
        .to_str()
        .ok_or_else(|| AdapterError::Domain("non-UTF-8 resolved runner".into()))?;
    let original_runner = available
        .iter()
        .filter_map(|v| v["runnerPath"].as_str())
        .find(|runner| path(runner) == resolved_runner)
        .map(|runner| {
            if runner.starts_with('/') {
                resolved_runner
            } else {
                &resolved_runner[1..]
            }
        })
        .ok_or_else(|| AdapterError::Domain("resolved runner has no inventory mapping".into()))?;
    let kind = match result.runtime() {
        ContainerRuntime::Docker => "docker",
        ContainerRuntime::Podman => "podman",
        ContainerRuntime::AppleContainer => "appleContainer",
    };
    Ok(
        json!({"runtime":{"kind":kind,"fields":{}},"image":result.image(),"runnerPath":original_runner}),
    )
}
