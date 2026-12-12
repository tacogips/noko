use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use serde_json::{Value, json};
const fn hook(item: &'static str, why: &'static str) -> AdapterKind {
    AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "noko-server",
        item,
        why,
    })
}
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.MediaToolContainer",
        function: "profileKey",
        kind: AdapterKind::KnownDivergence {
            call: profile_key,
            relation: rejected_profile,
            finding: "P9-DIV-SA-B-01: Rust rejects relative runner paths and unpinned image digests accepted by the model profile key",
            applies: invalid_profile,
        },
    },
    AdapterEntry {
        module: "Services.MediaToolContainer",
        function: "admitTool",
        kind: hook(
            "noko_server::builtin_execution::media::tool_probe::admit",
            "noko_server::builtin_execution::media::tool_probe::admit: Tool admission executes runner probes with process custody, deadlines and cancellation; a modeled decision requires separating probe results from those asynchronous effects.",
        ),
    },
    AdapterEntry {
        module: "Services.MediaToolContainer",
        function: "cacheAdmission",
        kind: hook(
            "noko_server::builtin_execution::media::tools::ToolProfile::admit",
            "noko_server::builtin_execution::media::tools::ToolProfile::admit: The async admission combines process inspection, clock, cancellation and persistent cache reads and writes; exposing a modeled cache transition requires separating those effects.",
        ),
    },
    AdapterEntry {
        module: "Services.MediaToolContainer",
        function: "cacheLookup",
        kind: hook(
            "noko_server::builtin_execution::media::tools::ProbeCache::matches",
            "noko_server::builtin_execution::media::tools::ProbeCache::matches: The lookup reads persistent cache state after filesystem admission; a modeled in-memory lookup requires separating file I/O and identity checks.",
        ),
    },
];
fn profile_key(args: &Value) -> Result<Value, AdapterError> {
    use noko_sandbox::{
        ContainerInventory, ContainerLimits, ContainerRegistry, ContainerRuntime,
        ContainerSelection, ContainerTarget, DefaultContainerOverrides, ToolContainerProfile,
    };
    let p = &args["profile"];
    let kind = p["runtime"]["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("runtime".into()))?;
    let runtime = match kind {
        "docker" => ContainerRuntime::Docker,
        "podman" => ContainerRuntime::Podman,
        _ => return Err(AdapterError::Domain("only non-Apple profiles".into())),
    };
    let runner = p["runner"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("runner".into()))?;
    let digest = p["image"]["imageId"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("imageId".into()))?;
    if p["runnerTrusted"] != true || p["image"]["tagged"] != false || p["inputMounts"] != json!([])
    {
        return Err(AdapterError::Domain(
            "trusted untagged profile without mounts required".into(),
        ));
    }
    let mut inventory = ContainerInventory::default();
    if inventory
        .register(runtime, runner.into(), [digest.to_owned()])
        .is_err()
    {
        return Ok(json!({"rejected": true}));
    }
    let selection = ContainerSelection::Concrete(ContainerTarget::Runtime {
        runtime,
        image: Some(digest.to_owned()),
        runner_path: Some(runner.into()),
    });
    let resolved = ContainerRegistry::default()
        .resolve(
            &selection,
            &DefaultContainerOverrides::default(),
            &inventory,
        )
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    let Ok(profile) = ToolContainerProfile::new(resolved, ContainerLimits::default()) else {
        return Ok(json!({"rejected": true}));
    };
    let actual_kind = match profile.runtime() {
        ContainerRuntime::Docker => "docker",
        ContainerRuntime::Podman => "podman",
        ContainerRuntime::AppleContainer => "appleContainer",
    };
    Ok(
        json!({"runtime":{"kind":actual_kind,"fields":{}},"runner":profile.runner_path().to_string_lossy(),"digest":profile.image().as_str()}),
    )
}

fn invalid_profile(args: &Value) -> bool {
    let p = &args["profile"];
    let runner = p["runner"].as_str().unwrap_or_default();
    let digest = p["image"]["imageId"].as_str().unwrap_or_default();
    !std::path::Path::new(runner).is_absolute()
        || !digest.strip_prefix("sha256:").is_some_and(|s| {
            s.len() == 64
                && s.bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        })
}
fn rejected_profile(_: &Value, rust: &Value, oracle: &Value) -> bool {
    rust["rejected"] == true && oracle.is_object()
}
