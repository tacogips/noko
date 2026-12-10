//! Deterministic hashes for formal specifications and generated vectors.
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
};

/// Per-module generated input and vector fingerprints.
#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Sidecar {
    pub module: String,
    pub seeds: BTreeMap<String, String>,
    pub counts: BTreeMap<String, usize>,
    pub vectors_sha256: String,
    pub inputs: BTreeMap<String, String>,
}

/// Hex-encoded SHA-256 of bytes.
pub fn sha256(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn hash_file(path: &Path) -> Result<String, String> {
    fs::read(path)
        .map(|data| sha256(&data))
        .map_err(|e| format!("{}: {e}", path.display()))
}

fn collect(root: &Path, relative: &Path, result: &mut BTreeSet<String>) -> Result<(), String> {
    let dir = root.join(relative);
    let entries = fs::read_dir(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| e.to_string())?;
        let path = relative.join(entry.file_name());
        let kind = entry.file_type().map_err(|e| e.to_string())?;
        if kind.is_dir() {
            collect(root, &path, result)?;
        } else if kind.is_file() {
            result.insert(path.to_string_lossy().replace('\\', "/"));
        } else {
            return Err(format!("unsupported input {}", path.display()));
        }
    }
    Ok(())
}

/// Compute the exact input fingerprints for a module sidecar.
pub fn module_inputs(root: &Path, module: &str) -> Result<BTreeMap<String, String>, String> {
    let registry =
        crate::registry::RegistrySnapshot::load(&root.join("testdata/formal/registry.json"))
            .map_err(|e| e.to_string())?;
    let entry = registry
        .entries
        .iter()
        .find(|e| e.module == module)
        .ok_or_else(|| format!("unknown module {module}"))?;
    let (_, name) = module.rsplit_once('.').ok_or("invalid module")?;
    let spec_path = module.replace('.', "/");
    let group = &entry.group;
    let group_dir = match group.as_str() {
        "AgentsProtocol" => "agents_protocol",
        "PluginsGP" => "plugins_gp",
        "PluginsApple" => "plugins_apple",
        "PluginsMessaging" => "plugins_messaging",
        "PluginsPdf" => "plugins_pdf",
        "PluginsSWA" => "plugins_swa",
        "PluginsSocial" => "plugins_social",
        "PluginsStorage" => "plugins_storage",
        "PluginsWeb" => "plugins_web",
        "ServicesAdmission" => "services_admission",
        "ServicesPlatform" => "services_platform",
        "Common" => "common",
        "Foundation" => "foundation",
        "Core" => "core",
        "Runtime" => "runtime",
        _ => return Err(format!("unknown group {group}")),
    };
    let mut snake = String::new();
    for (i, c) in name.chars().enumerate() {
        if c.is_uppercase() && i > 0 {
            snake.push('_');
        }
        snake.extend(c.to_lowercase());
    }
    if matches!(
        module,
        "Services.AutonomousTaskPool" | "Services.TuiBotOrchestrator"
    ) {
        snake = "w10".into();
    } else if module == "Core.CacheBoundIO" {
        snake = "cache_bound_io".into();
    } else if module == "Agents.OpenRouterDecisions" {
        snake = "openrouter_decisions".into();
    }
    let required = [
        format!("formal/NokoSpec/{spec_path}.lean"),
        format!("crates/tooling/noko-formal-harness/src/gen/{group_dir}/{snake}.rs"),
    ];
    let specific = format!("formal/Oracle/Groups/{group}/{name}.lean");
    let dispatch = if root.join(&specific).is_file() {
        specific
    } else {
        format!("formal/Oracle/Groups/{group}/Registry.lean")
    };
    let mut paths: BTreeSet<String> = required.into_iter().chain([dispatch]).collect();
    for path in [
        format!("formal/Oracle/Groups/{group}/Codecs/{name}.lean"),
        format!("formal/Oracle/Groups/{group}/Codecs.lean"),
    ] {
        if root.join(&path).is_file() {
            paths.insert(path);
        }
    }
    paths
        .into_iter()
        .map(|path| {
            let hash = hash_file(&root.join(&path))?;
            Ok((path, hash))
        })
        .collect()
}

fn state(root: &Path) -> Result<BTreeMap<String, String>, String> {
    let registry =
        crate::registry::RegistrySnapshot::load(&root.join("testdata/formal/registry.json"))
            .map_err(|e| e.to_string())?;
    let modules: BTreeSet<_> = registry.entries.iter().map(|e| e.module.as_str()).collect();
    let mut inputs = BTreeSet::new();
    collect(root, Path::new("formal/NokoSpec"), &mut inputs)?;
    collect(root, Path::new("formal/Oracle"), &mut inputs)?;
    for path in [
        "formal/NokoSpec.lean",
        "formal/Oracle.lean",
        "formal/lakefile.toml",
        "formal/lake-manifest.json",
        "testdata/formal/registry.json",
        "crates/tooling/noko-formal-harness/src/canon.rs",
        "crates/tooling/noko-formal-harness/src/vectors.rs",
        "crates/tooling/noko-formal-harness/src/generate.rs",
    ] {
        inputs.insert(path.into());
    }
    let mut covered = BTreeSet::new();
    let dir = root.join("testdata/formal");
    let mut sidecars = BTreeSet::new();
    let mut vectors = BTreeSet::new();
    for entry in fs::read_dir(&dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(module) = name.strip_suffix(".manifest.json") {
            sidecars.insert(module.to_owned());
        }
        if let Some(module) = name.strip_suffix(".jsonl") {
            vectors.insert(module.to_owned());
        }
    }
    for module in sidecars.union(&vectors) {
        if !modules.contains(module.as_str()) {
            return Err(format!("unknown module artifact: {module}"));
        }
        if !sidecars.contains(module) || !vectors.contains(module) {
            return Err(format!("missing vector or sidecar for {module}"));
        }
        let sidecar_path = dir.join(format!("{module}.manifest.json"));
        let sidecar: Sidecar =
            serde_json::from_slice(&fs::read(&sidecar_path).map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())?;
        if sidecar.module != *module {
            return Err(format!("sidecar module mismatch: {module}"));
        }
        if hash_file(&dir.join(format!("{module}.jsonl")))? != sidecar.vectors_sha256 {
            return Err(format!("stale vectors: {module}"));
        }
        let expected_inputs = module_inputs(root, module)?;
        if sidecar.inputs != expected_inputs {
            return Err(format!("stale or incomplete sidecar inputs: {module}"));
        }
        for (path, expected) in &sidecar.inputs {
            let path_buf = PathBuf::from(path);
            if path_buf.is_absolute()
                || path_buf
                    .components()
                    .any(|c| matches!(c, std::path::Component::ParentDir))
            {
                return Err(format!("invalid sidecar input: {path}"));
            }
            if hash_file(&root.join(&path_buf))? != *expected {
                return Err(format!("stale sidecar input: {path}"));
            }
            covered.insert(path.clone());
        }
    }
    inputs
        .difference(&covered)
        .map(|path| Ok((path.clone(), hash_file(&root.join(path))?)))
        .collect()
}

/// Rewrite the global manifest with the current set of uncovered inputs.
pub fn update_manifest(root: &Path) -> Result<(), String> {
    let entries = state(root)?;
    let mut data = serde_json::to_string_pretty(&entries).map_err(|e| e.to_string())?;
    data.push('\n');
    fs::write(root.join("testdata/formal/manifest.sha256.json"), data).map_err(|e| e.to_string())
}

/// Reject any missing, changed, or additional tracked input or stale module artifact.
pub fn verify_manifest(root: &Path) -> Result<(), String> {
    crate::storediff::migration::verify_immutable_fixtures(root)?;
    let path = root.join("testdata/formal/manifest.sha256.json");
    let expected: BTreeMap<String, String> =
        serde_json::from_slice(&fs::read(&path).map_err(|e| format!("{}: {e}", path.display()))?)
            .map_err(|e| e.to_string())?;
    let actual = state(root)?;
    if expected != actual {
        let differences: Vec<_> = expected
            .keys()
            .chain(actual.keys())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .filter(|p| expected.get(*p) != actual.get(*p))
            .collect();
        return Err(format!("stale manifest inputs: {differences:?}"));
    }
    Ok(())
}
