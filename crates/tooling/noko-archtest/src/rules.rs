//! Dependency and lint boundary rules.
use crate::{
    ArchViolation, RuleId,
    metadata::{Package, WorkspaceGraph},
    scan, violation,
};
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    fs,
    path::Path,
};

fn under(p: &Package, prefix: &str) -> bool {
    p.path.starts_with(prefix)
}
/// Upward edges that predate the layer rule, as exact package paths. This list
/// must only shrink: `noko-events` hosts its sources on the app supervisor.
// noko-adapter uses the shared plugin sandbox policy in noko-app-core (1.0);
// moving that module below the app layer is follow-up work.
const LAYER_BOUNDARY_EXEMPTIONS: &[(&str, &str)] = &[
    ("crates/services/noko-events", "crates/app/noko-app-core"),
    ("crates/services/noko-adapter", "crates/app/noko-app-core"),
];

/// Whether this edge points from a lower layer up into a presentation layer.
fn crosses_layer_boundary(p: &Package, dep: &Package) -> bool {
    if LAYER_BOUNDARY_EXEMPTIONS
        .iter()
        .any(|(from, to)| p.path == Path::new(from) && dep.path == Path::new(to))
    {
        return false;
    }
    ["crates/plugins", "crates/core", "crates/services"]
        .iter()
        .any(|lower| under(p, lower))
        && ["crates/app", "crates/tui"]
            .iter()
            .any(|upper| under(dep, upper))
}
fn bin_tier(name: &str) -> Option<u8> {
    let suffix = name.rsplit('-').next()?;
    match suffix {
        "reader" | "read" => Some(0),
        "writer" | "write" | "draft" => Some(1),
        "sender" | "send" | "deleter" | "admin" | "auth" | "broker" => Some(2),
        _ => None,
    }
}

fn plugin_dep_tier(p: &Package) -> Option<u8> {
    if !under(p, "crates/plugins") {
        return None;
    }
    match p.name.rsplit('-').next()? {
        "reader" | "read" => Some(0),
        "writer" | "write" | "draft" | "outbound" => Some(1),
        "sender" | "send" | "remove" | "delete" | "deleter" | "admin" | "broker" | "mailbox"
        | "ingest" => Some(2),
        _ => None,
    }
}

fn plugin_family(path: &Path) -> Option<&str> {
    let relative = path.strip_prefix("crates/plugins").ok()?;
    let mut components = relative.components();
    let family = components.next()?.as_os_str().to_str()?;
    components.next()?;
    Some(family)
}

#[derive(serde::Deserialize)]
struct UnitsManifest {
    units: Vec<Unit>,
}

#[derive(serde::Deserialize)]
struct Unit {
    #[serde(default)]
    tier_forbids: BTreeMap<String, Vec<String>>,
}

/// Load per-binary forbidden dependencies from the release catalog when present.
pub fn load_tier_forbids(root: &Path) -> anyhow::Result<BTreeMap<String, Vec<String>>> {
    let path = root.join("packaging/homebrew/units.toml");
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let manifest: UnitsManifest = toml::from_str(&fs::read_to_string(path)?)?;
    let mut forbids: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for unit in manifest.units {
        for (binary, dependencies) in unit.tier_forbids {
            forbids.entry(binary).or_default().extend(dependencies);
        }
    }
    Ok(forbids)
}

fn synthetic_closure(graph: &WorkspaceGraph, package: &Package) -> BTreeSet<String> {
    let mut pending = package.dependencies.clone();
    let mut seen = BTreeSet::new();
    while let Some(name) = pending.pop() {
        if seen.insert(name.clone())
            && let Some(dep) = graph.packages.iter().find(|p| p.name == name)
        {
            pending.extend(dep.dependencies.iter().cloned());
        }
    }
    seen
}

/// Check dependency rules against a graph, including transitive tier dependencies.
#[must_use]
pub fn check_graph(graph: &WorkspaceGraph) -> Vec<ArchViolation> {
    check_graph_with_forbids(graph, &BTreeMap::new())
}

/// Check graph rules and explicit per-binary dependency forbids.
#[must_use]
pub fn check_graph_with_forbids(
    graph: &WorkspaceGraph,
    tier_forbids: &BTreeMap<String, Vec<String>>,
) -> Vec<ArchViolation> {
    let mut result = Vec::new();
    for p in &graph.packages {
        let phase5 = ["noko-work", "noko-dirtxn", "noko-registry", "noko-pkg"];
        let phase4 = [
            "noko-workflow",
            "noko-memory",
            "noko-session",
            "noko-store-sqlite",
            "noko-loop",
            "noko-runner",
            "noko-distributed",
            "noko-specialist",
            "noko-observe",
            "noko-surface",
        ];
        let storage = [
            "noko-memory",
            "noko-sqlitex",
            "rusqlite",
            "libsqlite3-sys",
            "noko-store-sqlite",
        ];
        let isolated = [
            "noko-work",
            "noko-dirtxn",
            "noko-retention",
            "noko-registry",
            "noko-pkg",
        ];
        if phase4.contains(&p.name.as_str()) || isolated.contains(&p.name.as_str()) {
            let fallback;
            let closure = if let Some(closure) = graph.normal_closures.get(&p.name) {
                closure
            } else {
                fallback = synthetic_closure(graph, p);
                &fallback
            };
            for name in closure {
                let dep = name.as_str();
                let plugin = dep == "noko-plugin"
                    || graph
                        .packages
                        .iter()
                        .any(|pkg| pkg.name == *name && under(pkg, "crates/plugins"));
                let forbidden = (phase4.contains(&p.name.as_str()) && phase5.contains(&dep))
                    || (isolated.contains(&p.name.as_str()) && plugin)
                    || match p.name.as_str() {
                        "noko-surface" => true,
                        "noko-runner" => storage.contains(&dep) || dep == "noko-bot",
                        "noko-observe" => storage.contains(&dep) && dep != "noko-memory",
                        "noko-retention" => phase5.contains(&dep),
                        "noko-dirtxn" => {
                            storage.contains(&dep)
                                || ["noko-work", "noko-retention", "noko-registry", "noko-pkg"]
                                    .contains(&dep)
                        }
                        "noko-registry" => {
                            storage.contains(&dep)
                                || ["noko-work", "noko-retention", "noko-pkg"].contains(&dep)
                        }
                        "noko-work" => {
                            ["noko-dirtxn", "noko-registry", "noko-pkg", "noko-retention"]
                                .contains(&dep)
                        }
                        "noko-pkg" => ["noko-work", "noko-retention"].contains(&dep),
                        _ => false,
                    };
                if forbidden {
                    result.push(violation(
                        RuleId::CoreIsolation,
                        &p.path,
                        format!(
                            "{} transitively depends on forbidden normal dependency {}",
                            p.name, name
                        ),
                    ));
                }
            }
        }
        for name in &p.dependencies {
            let Some(dep) = graph.packages.iter().find(|x| &x.name == name) else {
                continue;
            };
            if under(p, "crates/foundation")
                && (!under(dep, "crates/foundation")
                    || !matches!(
                        (p.name.as_str(), dep.name.as_str()),
                        ("noko-kinko", "noko-procrun")
                            | ("noko-kinko", "noko-redact")
                            | ("noko-httpx", "noko-clock")
                            | ("noko-retry", "noko-clock")
                            | ("noko-procrun", "noko-clock")
                            | ("noko-routine", "noko-clock")
                            | ("noko-sqlitex", "noko-fsafe")
                            | (_, "noko-workspace-hack")
                    ))
            {
                result.push(violation(
                    RuleId::FoundationDeps,
                    &p.path,
                    format!("{} may not depend on {}", p.name, dep.name),
                ));
            }
            if (under(p, "crates/plugins")
                && [
                    "crates/core",
                    "crates/services",
                    "crates/app",
                    "crates/desktop",
                ]
                .iter()
                .any(|x| under(dep, x)))
                || (under(p, "crates/services") && under(dep, "crates/plugins"))
                || matches!((plugin_family(&p.path), plugin_family(&dep.path)), (Some(a), Some(b)) if a != b)
            {
                result.push(violation(
                    RuleId::PluginCoupling,
                    &p.path,
                    format!("{} may not depend on {}", p.name, dep.name),
                ));
            } else if crosses_layer_boundary(p, dep) {
                // Plugin edges into the app are already reported as coupling.
                result.push(violation(
                    RuleId::LayerBoundary,
                    &p.path,
                    format!("{} may not depend on {}", p.name, dep.name),
                ));
            }
        }
        if under(p, "bins") {
            let level = bin_tier(&p.name);
            let forbidden = tier_forbids.get(&p.name);
            let mut pending = p.dependencies.clone();
            let mut seen = HashSet::new();
            while let Some(name) = pending.pop() {
                if !seen.insert(name.clone()) {
                    continue;
                }
                if let Some(dep) = graph.packages.iter().find(|x| x.name == name) {
                    if forbidden.is_some_and(|names| names.contains(&name))
                        || level.is_some_and(|level| {
                            plugin_dep_tier(dep).is_some_and(|tier| tier > level)
                        })
                    {
                        result.push(violation(
                            RuleId::TierIsolation,
                            &p.path,
                            format!(
                                "{} transitively depends on forbidden tier dependency {}",
                                p.name, name
                            ),
                        ));
                    }
                    pending.extend(dep.dependencies.iter().cloned());
                }
            }
        }
    }
    result
}

/// Validate inherited or explicit lint settings and crate-level source attributes.
pub fn unsafe_code_boundary(
    root: &Path,
    graph: &WorkspaceGraph,
) -> anyhow::Result<Vec<ArchViolation>> {
    let root_manifest: toml::Value = fs::read_to_string(root.join("Cargo.toml"))?.parse()?;
    let workspace_lint = root_manifest
        .get("workspace")
        .and_then(|x| x.get("lints"))
        .and_then(|x| x.get("rust"))
        .and_then(|x| x.get("unsafe_code"))
        .and_then(toml::Value::as_str);
    let bridges = [
        "noko-fsafe",
        "noko-flock",
        "noko-procrun",
        "noko-plugin-apple",
        "noko-desktop",
    ];
    let mut out = Vec::new();
    for p in &graph.packages {
        let manifest = root.join(&p.path).join("Cargo.toml");
        let value: toml::Value = fs::read_to_string(&manifest)?.parse()?;
        let lints = value.get("lints");
        let inherited = lints
            .and_then(|x| x.get("workspace"))
            .and_then(toml::Value::as_bool)
            == Some(true);
        let explicit = lints
            .and_then(|x| x.get("rust"))
            .and_then(|x| x.get("unsafe_code"))
            .and_then(|x| {
                x.as_str()
                    .or_else(|| x.get("level").and_then(toml::Value::as_str))
            });
        let lint = if inherited { workspace_lint } else { explicit };
        if lint != Some("forbid") && !(lint == Some("deny") && bridges.contains(&p.name.as_str())) {
            out.push(violation(
                RuleId::UnsafeCodeBoundary,
                &p.path,
                format!("{} has invalid unsafe_code lint", p.name),
            ));
        }
        let package_root = root.join(&p.path);
        let mut files = Vec::new();
        for target in ["src", "tests", "examples", "benches", "build.rs"] {
            files.extend(scan::rust_files(&package_root.join(target))?);
        }
        for file in files {
            let text = fs::read_to_string(&file)?;
            let compact: String = scan::code_only(&text)
                .chars()
                .filter(|c| !c.is_whitespace())
                .collect();
            if compact.contains("#![allow(unsafe_code)]") {
                out.push(violation(
                    RuleId::UnsafeCodeBoundary,
                    file,
                    format!("{} permits crate-level unsafe code", p.name),
                ));
            }
        }
    }
    Ok(out)
}
