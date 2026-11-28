//! Typed release and plugin manifest models.
use crate::ReleaseError;
use serde::Deserialize;
use std::{collections::BTreeMap, path::Path};

#[derive(Debug, Clone, Deserialize)]
pub struct Manifest {
    pub units: Vec<Unit>,
}
#[derive(Debug, Clone, Deserialize)]
pub struct Unit {
    pub name: String,
    pub kind: UnitKind,
    pub standalone_only: bool,
    pub plugin_dir: Option<String>,
    pub binaries: Vec<String>,
    pub formulas: Vec<String>,
    pub targets: Vec<Target>,
    #[serde(default)]
    pub tier_forbids: BTreeMap<String, Vec<String>>,
    pub version_command: String,
    pub description: String,
    #[serde(default)]
    pub libexec: Vec<String>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum UnitKind {
    Formula,
    Cask,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Target {
    DarwinArm64,
    DarwinX64,
    LinuxArm64,
    LinuxX64,
}
impl Target {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::DarwinArm64 => "darwin-arm64",
            Self::DarwinX64 => "darwin-x64",
            Self::LinuxArm64 => "linux-arm64",
            Self::LinuxX64 => "linux-x64",
        }
    }
}
#[derive(Debug, Clone, Deserialize)]
pub struct TierRule {
    #[serde(default)]
    pub name: String,
    pub executable: String,
    #[serde(default)]
    pub workflow_ids: Vec<String>,
}
#[derive(Debug, Clone, Deserialize)]
pub struct PluginManifestRef {
    #[serde(default)]
    pub description: Option<String>,
    pub id: String,
    #[serde(default)]
    pub actions: Vec<TierRule>,
    #[serde(default)]
    pub events: Vec<TierRule>,
    #[serde(default)]
    pub startup: Vec<TierRule>,
}
pub fn parse_manifest(text: &str) -> Result<Manifest, ReleaseError> {
    Ok(toml::from_str(text)?)
}
pub fn load_manifest(path: &Path) -> Result<Manifest, ReleaseError> {
    parse_manifest(&std::fs::read_to_string(path)?)
}
