//! Dependency and lint boundary rules.
use crate::{
    ArchViolation, RuleId,
    metadata::{Package, WorkspaceGraph},
    scan, violation,
};
use std::{collections::HashSet, fs, path::Path};

fn under(p: &Package, prefix: &str) -> bool {
    p.path.starts_with(prefix)
}
fn tier(name: &str) -> Option<u8> {
    let suffix = name.rsplit('-').next()?;
    match suffix {
        "reader" | "read" => Some(0),
        "writer" | "write" | "draft" => Some(1),
        "sender" | "send" | "deleter" | "admin" | "auth" | "broker" => Some(2),
        _ => None,
    }
}

/// Check dependency rules against a graph, including transitive tier dependencies.
#[must_use]
pub fn check_graph(graph: &WorkspaceGraph) -> Vec<ArchViolation> {
    let mut result = Vec::new();
    for p in &graph.packages {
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
            {
                result.push(violation(
                    RuleId::PluginCoupling,
                    &p.path,
                    format!("{} may not depend on {}", p.name, dep.name),
                ));
            }
        }
        if under(p, "bins")
            && let Some(level) = tier(&p.name)
        {
            let mut pending = p.dependencies.clone();
            let mut seen = HashSet::new();
            while let Some(name) = pending.pop() {
                if !seen.insert(name.clone()) {
                    continue;
                }
                if tier(&name).is_some_and(|t| t > level) {
                    result.push(violation(
                        RuleId::TierIsolation,
                        &p.path,
                        format!("{} transitively depends on higher tier {}", p.name, name),
                    ));
                }
                if let Some(dep) = graph.packages.iter().find(|x| x.name == name) {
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
