//! Workspace package dependency graph.
use anyhow::Context;
use std::path::{Path, PathBuf};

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
}

impl WorkspaceGraph {
    /// Construct a graph from synthetic packages.
    #[must_use]
    pub fn new(packages: Vec<Package>) -> Self {
        Self { packages }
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
        Ok(Self { packages })
    }
}
