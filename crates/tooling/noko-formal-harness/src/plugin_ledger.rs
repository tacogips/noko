//! Validation of the crate-by-crate plugin Lean coverage ledger.
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::adapter::{AdapterEntry, AdapterKind, Exemption};
use crate::registry::RegistrySnapshot;
use noko_archtest::metadata::WorkspaceGraph;
use serde::Deserialize;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Ledger {
    pub version: u32,
    #[serde(rename = "crate")]
    pub crates: Vec<CrateRow>,
    #[serde(default)]
    pub ratified_needs_hook: Vec<RatifiedHook>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CrateRow {
    pub path: String,
    pub package: String,
    pub class: String,
    pub status: String,
    #[serde(default)]
    pub modules: Vec<String>,
    #[serde(default)]
    pub entries: Vec<String>,
    #[serde(default)]
    pub rust: Vec<String>,
    #[serde(default)]
    pub slice: String,
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub obligations: Vec<String>,
    #[serde(default)]
    pub decision_ref: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RatifiedHook {
    pub entry: String,
    pub decision: String,
}

/// Findings and migration counts from a ledger validation.
#[derive(Debug, Default)]
pub struct Report {
    pub errors: Vec<String>,
    pub statuses: BTreeMap<String, usize>,
    pub slices: BTreeMap<String, usize>,
    pub classes: BTreeMap<String, usize>,
    pub unratified_hooks: usize,
}

/// Parse and validate a ledger against a filesystem, registry, adapters and workspace graph.
pub fn validate(
    root: &Path,
    input: &str,
    registry: &RegistrySnapshot,
    adapters: &[(&str, AdapterEntry)],
    graph: &WorkspaceGraph,
) -> Result<Report, toml::de::Error> {
    let ledger: Ledger = toml::from_str(input)?;
    let mut report = Report::default();
    if ledger.version != 1 {
        report.errors.push("unsupported ledger version".into());
    }
    let mut paths = BTreeSet::new();
    let registry_names: BTreeSet<_> = registry
        .entries
        .iter()
        .map(|e| format!("{}/{}", e.module, e.function))
        .collect();
    let adapter_map: BTreeMap<_, _> = adapters
        .iter()
        .map(|(_, e)| (format!("{}/{}", e.module, e.function), e.kind))
        .collect();
    let dependencies = graph
        .packages
        .iter()
        .find(|p| p.name == "noko-formal-harness")
        .map(|p| &p.dependencies);
    let mut previous_path: Option<&str> = None;
    for row in &ledger.crates {
        if previous_path.is_some_and(|previous| previous > row.path.as_str()) {
            report
                .errors
                .push(format!("{}: rows not sorted by path", row.path));
        }
        previous_path = Some(&row.path);
        *report.statuses.entry(row.status.clone()).or_default() += 1;
        *report.classes.entry(row.class.clone()).or_default() += 1;
        *report.slices.entry(row.slice.clone()).or_default() += 1;
        let prefix = &row.path;
        if !paths.insert(row.path.clone()) {
            report.errors.push(format!("{prefix}: duplicate row"));
        }
        let crate_path = root.join(&row.path);
        let manifest = crate_path.join("Cargo.toml");
        match std::fs::read_to_string(&manifest)
            .ok()
            .and_then(|s| s.parse::<toml::Value>().ok())
            .and_then(|v| v.get("package")?.get("name")?.as_str().map(str::to_owned))
        {
            Some(name) if name == row.package => {}
            Some(_) => report.errors.push(format!("{prefix}: package mismatch")),
            None => report
                .errors
                .push(format!("{prefix}: missing or invalid crate manifest")),
        }
        if !matches!(row.class.as_str(), "B" | "C") {
            report.errors.push(format!("{prefix}: unknown class"));
        }
        if !matches!(row.status.as_str(), "modeled" | "exempt" | "residual") {
            report.errors.push(format!("{prefix}: unknown status"));
        }
        if (row.status == "residual" || !row.decision_ref.trim().is_empty())
            && !decision_resolves(root, &row.decision_ref)
        {
            report.errors.push(format!(
                "{prefix}: residual without decision or unresolved decision"
            ));
        }
        if row.status == "residual"
            && (row.obligations.is_empty() || row.obligations.iter().any(|o| o.trim().is_empty()))
        {
            report
                .errors
                .push(format!("{prefix}: residual without obligations"));
        }
        if (row.class == "B" && !matches!(row.status.as_str(), "modeled" | "residual"))
            || (row.class == "C" && row.status != "exempt")
        {
            report
                .errors
                .push(format!("{prefix}: class and status mismatch"));
        }
        if row.status == "exempt"
            && (row.category.trim().is_empty()
                || row.reason.trim().chars().count() < 40
                || row.reason.to_ascii_uppercase().contains("TODO")
                || row.reason.to_ascii_uppercase().contains("TBD"))
        {
            report.errors.push(format!("{prefix}: invalid exemption"));
        }
        if row.status == "modeled" {
            if row.modules.is_empty() || row.entries.is_empty() || row.rust.is_empty() {
                report.errors.push(format!(
                    "{prefix}: modeled row requires modules and entries and Rust references"
                ));
            }
            if !dependencies.is_some_and(|deps| deps.contains(&row.package)) {
                report
                    .errors
                    .push(format!("{prefix}: missing direct harness dependency"));
            }
        }
        for module in &row.modules {
            let Some(rest) = module.strip_prefix("NokoSpec.") else {
                report
                    .errors
                    .push(format!("{prefix}: invalid module {module}"));
                continue;
            };
            if !root
                .join("formal/NokoSpec")
                .join(format!("{}.lean", rest.replace('.', "/")))
                .is_file()
            {
                report
                    .errors
                    .push(format!("{prefix}: missing module {module}"));
            }
        }
        for entry in &row.entries {
            if !registry_names.contains(entry) {
                report
                    .errors
                    .push(format!("{prefix}: missing registry entry {entry}"));
            }
            if !adapter_map.get(entry).is_some_and(|kind| {
                matches!(
                    kind,
                    AdapterKind::Direct { .. }
                        | AdapterKind::Relational { .. }
                        | AdapterKind::KnownDivergence { .. }
                )
            }) {
                report
                    .errors
                    .push(format!("{prefix}: entry is not runnable {entry}"));
            }
        }
        for reference in &row.rust {
            let Some((file, name)) = reference.rsplit_once(':') else {
                report
                    .errors
                    .push(format!("{prefix}: invalid Rust reference {reference}"));
                continue;
            };
            let source = crate_path.join("src").join(file);
            if !std::fs::read_to_string(source).is_ok_and(|s| has_function(&s, name)) {
                report
                    .errors
                    .push(format!("{prefix}: missing Rust function {reference}"));
            }
        }
    }
    let plugin_dir = root.join("crates/plugins");
    if let Ok(families) = std::fs::read_dir(plugin_dir) {
        for family in families.flatten() {
            if let Ok(crates) = std::fs::read_dir(family.path()) {
                for plugin in crates.flatten() {
                    if plugin.path().join("Cargo.toml").is_file() {
                        let path = format!(
                            "crates/plugins/{}/{}",
                            family.file_name().to_string_lossy(),
                            plugin.file_name().to_string_lossy()
                        );
                        if !paths.contains(&path) {
                            report.errors.push(format!("{path}: missing ledger row"));
                        }
                    }
                }
            }
        }
    } else {
        report.errors.push("missing plugin directory".into());
    }
    let live_hooks: BTreeSet<_> = adapters
        .iter()
        .filter(|(group, entry)| {
            group.starts_with("Plugins")
                && matches!(entry.kind, AdapterKind::Exempt(Exemption::NeedsHook { .. }))
        })
        .map(|(_, entry)| format!("{}/{}", entry.module, entry.function))
        .collect();
    let mut recorded_hooks = BTreeSet::new();
    for hook in &ledger.ratified_needs_hook {
        if !recorded_hooks.insert(hook.entry.as_str()) {
            report
                .errors
                .push(format!("{}: duplicate NeedsHook", hook.entry));
        }
        if !live_hooks.contains(&hook.entry) {
            report
                .errors
                .push(format!("{}: stale NeedsHook", hook.entry));
        }
        if hook.decision != "D-P9-NEEDSHOOK-RATIFIED" {
            report
                .errors
                .push(format!("{}: invalid NeedsHook decision", hook.entry));
        }
    }
    for (group, entry) in adapters {
        if group.starts_with("Plugins")
            && matches!(entry.kind, AdapterKind::Exempt(Exemption::NeedsHook { .. }))
        {
            let key = format!("{}/{}", entry.module, entry.function);
            if !ledger
                .ratified_needs_hook
                .iter()
                .any(|h| h.entry == key && h.decision == "D-P9-NEEDSHOOK-RATIFIED")
            {
                report.unratified_hooks += 1;
                report.errors.push(format!("{key}: unratified NeedsHook"));
            }
        }
    }
    Ok(report)
}

fn has_function(source: &str, name: &str) -> bool {
    let needle = format!("fn {name}");
    source.match_indices(&needle).any(|(start, _)| {
        let before = source[..start].chars().next_back();
        let after = source[start + needle.len()..].chars().next();
        let identifier = |c: char| c == '_' || c.is_alphanumeric();
        !before.is_some_and(identifier) && !after.is_some_and(identifier)
    })
}

fn decision_resolves(root: &Path, reference: &str) -> bool {
    let Some(anchor) = reference.strip_prefix("target/IMPL-07/p7-decisions.md#") else {
        return false;
    };
    let Ok(decisions) = std::fs::read_to_string(root.join("impl-plans/records/p7-decisions.md"))
    else {
        return false;
    };
    let (id, qualifier) = anchor
        .split_once(": ")
        .map_or((anchor, None), |(id, q)| (id, Some(q)));
    if id.is_empty() || qualifier.is_some_and(str::is_empty) {
        return false;
    }
    decisions.lines().any(|line| {
        let line = line.trim_start_matches('#').trim_start();
        let line = line.strip_prefix("- ").unwrap_or(line);
        let line = line
            .split_once(". ")
            .filter(|(n, _)| n.chars().all(|c| c.is_ascii_digit()))
            .map_or(line, |(_, rest)| rest);
        let Some(tail) = line.strip_prefix(id) else {
            return false;
        };
        if tail.starts_with(|c: char| c.is_ascii_alphanumeric() || c == '-') {
            return false;
        }
        match qualifier {
            None => true,
            Some(q) => [" on ", " applied to "].iter().any(|prefix| {
                tail.strip_prefix(prefix)
                    .and_then(|tail| tail.strip_prefix(q))
                    .is_some_and(|tail| {
                        tail.is_empty()
                            || tail.starts_with(|c: char| !c.is_ascii_alphanumeric() && c != '-')
                    })
            }),
        }
    })
}
