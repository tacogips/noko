//! Independent inventories; these inputs are never inferred from parity rows.
pub mod noko;
pub mod overlay;
pub mod riela_addons;
pub mod upstream;

use crate::{InventoryRow, ParityError};
use serde::Serialize;

/// Discover plugin CLI commands from the argument-validation match arms.
/// These references describe the CLI implementation, not surface catalog entries.
pub fn plugin_cli_ids(
    root: &std::path::Path,
) -> Result<std::collections::BTreeSet<String>, ParityError> {
    fn arms(path: &std::path::Path, start: &str) -> Result<Vec<String>, ParityError> {
        let source = std::fs::read_to_string(path)?;
        let (prefix, section) = source.split_once(start).ok_or_else(|| {
            ParityError::Invalid(format!(
                "missing plugin CLI validation in {}",
                path.display()
            ))
        })?;
        let indent = prefix.rsplit('\n').next().unwrap_or("").len() + 4;
        let literals = regex::Regex::new(r#"\"([^\"]+)\""#)
            .map_err(|error| ParityError::Invalid(error.to_string()))?;
        let mut names = Vec::new();
        let mut terminated = false;
        for line in section.lines() {
            let trimmed = line.trim_start();
            if line.len() - trimmed.len() != indent {
                continue;
            }
            if trimmed.starts_with("_ => false") {
                terminated = true;
                break;
            }
            if !line.contains("=>") {
                continue;
            }
            let patterns = line.split_once("=>").map_or("", |(patterns, _)| patterns);
            names.extend(
                literals
                    .captures_iter(patterns)
                    .map(|capture| capture[1].to_owned()),
            );
        }
        if names.is_empty() || !terminated {
            return Err(ParityError::Invalid(format!(
                "empty plugin CLI validation in {}",
                path.display()
            )));
        }
        Ok(names)
    }
    let mut ids = std::collections::BTreeSet::new();
    for name in arms(
        &root.join("src/commands/plugin.rs"),
        "let valid = match operation.as_str() {",
    )? {
        ids.insert(format!("noko-cli:plugin {name}"));
    }
    for name in arms(
        &root.join("src/commands/plugin/config.rs"),
        "match args.first().map(String::as_str) {",
    )? {
        ids.insert(format!("noko-cli:plugin config {name}"));
    }
    Ok(ids)
}

/// Discover optional, independently validated Noko mapping targets.
pub fn known_ids(
    root: &std::path::Path,
) -> Result<std::collections::BTreeSet<String>, ParityError> {
    let mut ids = noko::crate_ids(root)?;
    ids.extend(plugin_cli_ids(root)?);
    Ok(ids)
}

#[cfg(test)]
mod cli_tests {
    #[test]
    fn nested_validation_arms_do_not_end_or_pollute_discovery() {
        let root =
            std::env::temp_dir().join(format!("noko-plugin-inventory-{}", std::process::id()));
        let commands = root.join("src/commands/plugin");
        std::fs::create_dir_all(&commands).unwrap();
        std::fs::write(
            commands.with_extension("rs"),
            "    let valid = match operation.as_str() {\n        \"search\" => match x {\n            \"nested\" => true,\n            _ => false,\n        },\n        \"download\" => true,\n        _ => false,\n    };\n",
        )
        .unwrap();
        std::fs::write(
            commands.join("config.rs"),
            "    match args.first().map(String::as_str) {\n        Some(\"show\" | \"deny\") => true,\n        _ => false,\n    }\n",
        )
        .unwrap();
        let ids = super::plugin_cli_ids(&root).unwrap();
        std::fs::remove_dir_all(&root).unwrap();
        assert!(ids.contains("noko-cli:plugin download"));
        assert!(ids.contains("noko-cli:plugin config deny"));
        assert!(!ids.contains("noko-cli:plugin nested"));
    }

    #[test]
    fn discovers_plugin_commands_from_validation() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let ids = super::plugin_cli_ids(&root).unwrap();
        for name in [
            "search",
            "download",
            "exec",
            "config show",
            "config deny",
            "config allow",
            "config set-auto-install",
            "config set-sandbox",
        ] {
            assert!(
                ids.contains(&format!("noko-cli:plugin {name}")),
                "missing {name}"
            );
        }
        assert!(!ids.contains("noko-cli:plugin invented"));
    }
}

#[derive(Serialize)]
struct InventoryLedger<'a> {
    row: &'a [InventoryRow],
}

/// Serialize explicitly reviewed inventory rows to a TOML ledger.
/// Callers must assign mappings, scenarios, comparison and wave before emitting.
pub fn emit(rows: &[InventoryRow]) -> Result<String, ParityError> {
    toml::to_string_pretty(&InventoryLedger { row: rows })
        .map_err(|error| ParityError::Invalid(format!("inventory serialization: {error}")))
}

/// Construct an explicitly unreviewed ledger from independent source identifiers.
/// Each row has no scenarios, so coverage rejects the draft until a human reviews it.
#[must_use]
pub fn draft(ids: impl IntoIterator<Item = String>) -> Vec<InventoryRow> {
    use crate::{Comparison, InventoryId, InventoryKind, NokoRef, UpstreamRef, Wave};
    ids.into_iter()
        .map(|id| {
            let is_surface = id.starts_with("surface:");
            let is_manifest = id.starts_with("plugin:");
            let is_tool = id.starts_with("tool:");
            let kind = if id.contains(":actions:") {
                InventoryKind::PluginAction
            } else if id.contains(":commands:") {
                InventoryKind::PluginCommand
            } else if id.contains(":hooks:") {
                InventoryKind::PluginHook
            } else if is_tool {
                InventoryKind::StandaloneTool
            } else {
                InventoryKind::Feature
            };
            InventoryRow {
                id: InventoryId(id.clone()),
                kind,
                upstream: UpstreamRef {
                    audit_id: (!is_surface && !is_manifest && !is_tool).then(|| id.clone()),
                    entry: if is_surface || is_manifest || is_tool {
                        "UNREVIEWED".into()
                    } else {
                        id.clone()
                    },
                },
                noko: NokoRef {
                    surface_op_id: id.strip_prefix("surface:").map(str::to_owned),
                    manifest_ref: (is_manifest || is_tool).then(|| id.clone()),
                    entry: if is_surface || is_manifest || is_tool {
                        id
                    } else {
                        "UNREVIEWED".into()
                    },
                },
                platforms: vec![],
                scenarios: vec![],
                comparison: Comparison::Equivalent,
                difference: None,
                wave: Wave::Now,
            }
        })
        .collect()
}

/// Reconstruct the independent required ID set from pinned sources and project manifests.
pub fn required_ids(
    root: &std::path::Path,
    trees_path: &std::path::Path,
    vemna_root: Option<&std::path::Path>,
    path: &std::ffi::OsStr,
) -> Result<std::collections::BTreeSet<String>, ParityError> {
    let mut trees: noko_audit::PinnedTrees = serde_json::from_slice(&std::fs::read(trees_path)?)?;
    trees
        .resolve_tree_roots(vemna_root)
        .map_err(|e| ParityError::Invalid(e.to_string()))?;
    if trees.noko.is_relative() {
        trees.noko = root.join(&trees.noko);
    }
    let mut ids: std::collections::BTreeSet<String> = upstream::extract_from_trees(&trees, path)?
        .into_iter()
        .collect();
    ids.extend(upstream::runtime_ids(&std::fs::read_to_string(
        root.join("design-docs/specs/design-verification-cutover.md"),
    )?)?);
    ids.extend(noko::extract(root)?);
    let swift = std::fs::read_to_string(
        trees
            .riela
            .path
            .join("Sources/RielaAddons/RielaAddons.swift"),
    )?;
    let names = riela_addons::parse(&swift)?;
    let data =
        std::fs::read_to_string(root.join("crates/services/noko-plugin/src/catalog/data.rs"))?;
    riela_addons::reconcile_d20(&names, &data)?;
    ids.extend(names.into_iter().map(|id| format!("addon:{id}")));
    Ok(ids)
}
