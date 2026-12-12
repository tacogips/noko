//! Reconcile release declarations with their live workspace sources.
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

use crate::{
    manifest::{PluginManifestRef, Target, UnitKind, load_manifest},
    render::{render_cask, render_formula},
    validate::{ValidationError, validate_present_workspace_catalog},
};

/// The Phase 8 desktop cask is outside cutover acceptance:
/// `impl-plans/completed/p10-cutover-verification.md:83`.
const PHASE_8_EXEMPT_BINARY: &str = "noko-app";

/// Counts obtained from the actual release catalog and workspace.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CatalogCounts {
    pub units: usize,
    pub binaries: usize,
    pub formulas: usize,
    pub casks: usize,
    pub bins_dirs: usize,
    pub plugin_manifests: usize,
}

fn directories(path: &Path, errors: &mut Vec<ValidationError>) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    match std::fs::read_dir(path) {
        Ok(entries) => {
            for entry in entries {
                match entry {
                    Ok(entry) => match entry.file_type() {
                        Ok(kind) if kind.is_dir() => {
                            names.insert(entry.file_name().to_string_lossy().into_owned());
                        }
                        Ok(_) => {}
                        Err(e) => {
                            errors.push(ValidationError(format!("{}: {e}", entry.path().display())))
                        }
                    },
                    Err(e) => errors.push(ValidationError(format!("{}: {e}", path.display()))),
                }
            }
        }
        Err(e) => errors.push(ValidationError(format!("{}: {e}", path.display()))),
    }
    names
}

/// Verify that release units, binary sources and plugin manifests form a bijection.
pub fn reconcile_live_catalog(root: &Path) -> Result<CatalogCounts, Vec<ValidationError>> {
    let manifest = load_manifest(&root.join("packaging/homebrew/units.toml"))
        .map_err(|e| vec![ValidationError(format!("release manifest: {e}"))])?;
    let bins_root = root.join("bins");
    let plugins_root = root.join("crates/plugins");
    let mut errors = validate_present_workspace_catalog(&manifest, &bins_root, &plugins_root)
        .err()
        .unwrap_or_default();
    let bins_dirs = directories(&bins_root, &mut errors);
    let plugin_dirs = directories(&plugins_root, &mut errors);
    let root_bin = std::fs::read_to_string(root.join("Cargo.toml"))
        .map_err(|e| e.to_string())
        .and_then(|s| toml::from_str::<toml::Value>(&s).map_err(|e| e.to_string()))
        .map(|v| {
            v.get("bin")
                .and_then(toml::Value::as_array)
                .is_some_and(|bins| {
                    bins.iter()
                        .any(|b| b.get("name").and_then(toml::Value::as_str) == Some("noko"))
                })
        })
        .unwrap_or_else(|e| {
            errors.push(ValidationError(format!("root Cargo.toml: {e}")));
            false
        });
    if !root_bin {
        errors.push(ValidationError("missing root noko binary".into()));
    }
    let mut binaries: BTreeMap<&str, usize> = BTreeMap::new();
    let mut plugin_units: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    let checksums: BTreeMap<_, _> = [
        Target::DarwinArm64,
        Target::DarwinX64,
        Target::LinuxArm64,
        Target::LinuxX64,
    ]
    .into_iter()
    .map(|t| (t, "0".repeat(64)))
    .collect();
    let mut formulas = 0;
    let mut casks = 0;
    for unit in &manifest.units {
        if let Some(dir) = unit.plugin_dir.as_deref() {
            plugin_units.entry(dir).or_default().push(&unit.name);
            if dir
                .split('/')
                .any(|part| part.eq_ignore_ascii_case("apple"))
            {
                errors.push(ValidationError(format!(
                    "Apple plugin directory forbidden: {dir}"
                )));
            }
        }
        for binary in &unit.binaries {
            *binaries.entry(binary).or_default() += 1;
            let source_count = usize::from(bins_dirs.contains(binary))
                + usize::from(binary == "noko" && root_bin)
                + usize::from(
                    binary == PHASE_8_EXEMPT_BINARY
                        && !bins_dirs.contains(binary)
                        && unit.name == PHASE_8_EXEMPT_BINARY
                        && unit.kind == UnitKind::Cask,
                );
            if source_count != 1 {
                errors.push(ValidationError(format!(
                    "missing binary source {binary} or ambiguous source count: {source_count}"
                )));
            }
        }
        match unit.kind {
            UnitKind::Formula => {
                for formula in &unit.formulas {
                    formulas += 1;
                    match render_formula(
                        &manifest,
                        formula,
                        "0.0.0",
                        "https://example.invalid",
                        &checksums,
                    ) {
                        Ok(text) if text.to_lowercase().contains("gateway") => errors.push(
                            ValidationError(format!("gateway in rendered formula {formula}")),
                        ),
                        Ok(_) => {}
                        Err(e) => errors.push(ValidationError(format!("formula {formula}: {e}"))),
                    }
                }
            }
            UnitKind::Cask => {
                casks += 1;
                match render_cask(&manifest, "0.0.0", &"0".repeat(64)) {
                    Ok(text) if text.to_lowercase().contains("gateway") => errors.push(
                        ValidationError(format!("gateway in rendered cask {}", unit.name)),
                    ),
                    Ok(_) => {}
                    Err(e) => errors.push(ValidationError(format!("cask {}: {e}", unit.name))),
                }
            }
        }
    }
    for (binary, count) in &binaries {
        if *count != 1 {
            errors.push(ValidationError(format!(
                "binary declared by {count} units: {binary}"
            )));
        }
    }
    for name in &bins_dirs {
        if binaries.get(name.as_str()).copied().unwrap_or_default() != 1 {
            errors.push(ValidationError(format!(
                "bins dir not in exactly one unit: {name}"
            )));
        }
    }
    let mut plugin_manifests = 0;
    for name in &plugin_dirs {
        let path = plugins_root.join(name).join("noko-plugin.toml");
        if !path.exists() {
            continue;
        }
        plugin_manifests += 1;
        if name
            .split(['-', '_'])
            .any(|part| part.eq_ignore_ascii_case("apple"))
        {
            errors.push(ValidationError(format!(
                "Apple plugin directory forbidden: {name}"
            )));
        }
        let dir = format!("crates/plugins/{name}");
        let owners = plugin_units
            .get(dir.as_str())
            .map(Vec::as_slice)
            .unwrap_or_default();
        if owners.len() != 1 {
            errors.push(ValidationError(format!(
                "plugin manifest not owned by exactly one unit: {name}"
            )));
        }
        match std::fs::read_to_string(&path)
            .map_err(|e| e.to_string())
            .and_then(|s| toml::from_str::<PluginManifestRef>(&s).map_err(|e| e.to_string()))
        {
            Ok(plugin) => {
                for owner in owners {
                    if owner.strip_prefix("noko-") != Some(plugin.id.as_str()) {
                        errors.push(ValidationError(format!(
                            "plugin id mismatch {name}: {} for {owner}",
                            plugin.id
                        )));
                    }
                }
            }
            Err(e) => errors.push(ValidationError(format!("{}: {e}", path.display()))),
        }
    }
    for dir in plugin_units.keys() {
        let path = root.join(dir).join("noko-plugin.toml");
        if !path.is_file() {
            errors.push(ValidationError(format!(
                "missing plugin manifest {}",
                path.display()
            )));
        }
    }
    let counts = CatalogCounts {
        units: manifest.units.len(),
        binaries: manifest.units.iter().map(|u| u.binaries.len()).sum(),
        formulas,
        casks,
        bins_dirs: bins_dirs.len(),
        plugin_manifests,
    };
    if errors.is_empty() {
        Ok(counts)
    } else {
        Err(errors)
    }
}
