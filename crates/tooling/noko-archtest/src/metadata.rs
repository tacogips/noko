//! Workspace package dependency graph.
use anyhow::Context;
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    path::{Path, PathBuf},
};

/// A workspace package and its direct workspace dependencies.
#[derive(Clone, Debug)]
pub struct Package {
    pub name: String,
    pub path: PathBuf,
    pub dependencies: Vec<String>,
}

/// Workspace graph used by architectural rules.
#[derive(Clone, Debug, Default)]
pub struct WorkspaceGraph {
    pub packages: Vec<Package>,
    /// Resolved normal dependency closure for each workspace package.
    pub normal_closures: BTreeMap<String, BTreeSet<String>>,
}

impl WorkspaceGraph {
    /// Construct a graph from synthetic packages.
    #[must_use]
    pub fn new(packages: Vec<Package>) -> Self {
        Self {
            packages,
            normal_closures: BTreeMap::new(),
        }
    }

    /// Construct a graph with explicit normal dependency closures.
    #[must_use]
    pub fn with_normal_closures(
        packages: Vec<Package>,
        normal_closures: BTreeMap<String, BTreeSet<String>>,
    ) -> Self {
        Self {
            packages,
            normal_closures,
        }
    }

    /// Load workspace members and resolved edges using Cargo metadata.
    pub fn load(root: &Path) -> anyhow::Result<Self> {
        let metadata = cargo_metadata::MetadataCommand::new()
            .manifest_path(root.join("Cargo.toml"))
            .exec()
            .context("loading workspace metadata")?;
        let members = &metadata.workspace_members;
        let packages = metadata
            .packages
            .iter()
            .filter(|p| members.contains(&p.id))
            .map(|p| {
                let path = p
                    .manifest_path
                    .as_std_path()
                    .parent()
                    .unwrap_or(root)
                    .strip_prefix(metadata.workspace_root.as_std_path())
                    .unwrap_or_else(|_| p.manifest_path.as_std_path().parent().unwrap_or(root))
                    .to_path_buf();
                let dependencies = metadata
                    .resolve
                    .as_ref()
                    .and_then(|r| r.nodes.iter().find(|n| n.id == p.id))
                    .map(|n| {
                        n.deps
                            .iter()
                            .filter_map(|d| {
                                metadata
                                    .packages
                                    .iter()
                                    .find(|q| q.id == d.pkg && members.contains(&q.id))
                                    .map(|q| q.name.to_string())
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                Package {
                    name: p.name.to_string(),
                    path,
                    dependencies,
                }
            })
            .collect();
        let mut normal_closures = BTreeMap::new();
        if let Some(resolve) = &metadata.resolve {
            for member in metadata.packages.iter().filter(|p| members.contains(&p.id)) {
                let mut pending = vec![member.id.clone()];
                let mut seen = HashSet::new();
                let mut names = BTreeSet::new();
                seen.insert(member.id.clone());
                while let Some(id) = pending.pop() {
                    if let Some(node) = resolve.nodes.iter().find(|node| node.id == id) {
                        for dep in node.deps.iter().filter(|dep| {
                            dep.dep_kinds
                                .iter()
                                .any(|kind| kind.kind == cargo_metadata::DependencyKind::Normal)
                        }) {
                            if let Some(package) =
                                metadata.packages.iter().find(|p| p.id == dep.pkg)
                            {
                                names.insert(package.name.to_string());
                            }
                            if seen.insert(dep.pkg.clone()) {
                                pending.push(dep.pkg.clone());
                            }
                        }
                    }
                }
                normal_closures.insert(member.name.to_string(), names);
            }
        }
        Ok(Self {
            packages,
            normal_closures,
        })
    }
}
