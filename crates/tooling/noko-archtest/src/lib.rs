//! Architectural checks for a workspace.
pub mod metadata;
pub mod policy;
pub use policy::{PolicyAllowlist, check_cutover_policy};
pub mod rules;
pub mod scan;

use std::path::{Path, PathBuf};

use noko_workspace_hack as _;

/// The architectural invariant that was violated.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RuleId {
    FoundationDeps,
    TierIsolation,
    PluginCoupling,
    UnsafeCodeBoundary,
    EnvIsolation,
    GatewayBan,
    FileLengthLimit,
    CoreIsolation,
    CutoverWording,
    LegacyNamespace,
    AppleWorkflowPlugin,
    UnsafeExactSet,
    /// A plugin, core or service package depends on an app or TUI package.
    LayerBoundary,
    /// D39: production code references a removed path/container environment variable.
    RemovedPathEnvVars,
    /// D39: production CLI/command code parses a removed per-command path override flag.
    RemovedCliPathFlags,
}

/// A rule violation and its location.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ArchViolation {
    pub rule: RuleId,
    pub path: PathBuf,
    pub message: String,
}

/// Paths explicitly exempted from the environment isolation rule, relative to the root.
#[derive(Clone, Debug)]
pub struct ArchConfig {
    pub env_exemptions: Vec<PathBuf>,
}

impl Default for ArchConfig {
    fn default() -> Self {
        Self {
            // P7-01 / AMB-03: this root composition module captures the process environment.
            env_exemptions: vec![PathBuf::from("src/composition/env.rs")],
        }
    }
}

/// Check all rules against the workspace at `root`.
pub fn check_workspace(root: &Path) -> anyhow::Result<Vec<ArchViolation>> {
    check_workspace_with_config(root, &ArchConfig::default())
}

/// Check a workspace with explicit environment adapter exemptions.
pub fn check_workspace_with_config(
    root: &Path,
    config: &ArchConfig,
) -> anyhow::Result<Vec<ArchViolation>> {
    let graph = metadata::WorkspaceGraph::load(root)?;
    let forbids = rules::load_tier_forbids(root)?;
    let mut violations = rules::check_graph_with_forbids(&graph, &forbids);
    violations.extend(rules::unsafe_code_boundary(root, &graph)?);
    violations.extend(scan::check_files(root, config)?);
    Ok(violations)
}

pub(crate) fn violation(
    rule: RuleId,
    path: impl Into<PathBuf>,
    message: impl Into<String>,
) -> ArchViolation {
    ArchViolation {
        rule,
        path: path.into(),
        message: message.into(),
    }
}
