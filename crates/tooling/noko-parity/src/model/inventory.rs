use super::{CaseId, DifferenceId, InventoryId};
use serde::{Deserialize, Serialize};

/// The source of an inventory entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum InventoryKind {
    Feature,
    PluginAction,
    PluginCommand,
    PluginHook,
    StandaloneTool,
    Absence,
    NokoOnly,
}

/// Comparison strategy for an inventory entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Comparison {
    Equivalent,
    Difference,
    Normalized,
    ExitClass,
    SideEffects,
    NokoContract,
    Absent,
    Deferred,
}

/// When a scenario is expected to run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Wave {
    Now,
    AfterExt,
    AfterImpl11,
}

/// Upstream inventory reference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UpstreamRef {
    pub audit_id: Option<String>,
    pub entry: String,
}

/// Noko inventory reference.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NokoRef {
    pub surface_op_id: Option<String>,
    pub manifest_ref: Option<String>,
    pub entry: String,
}

/// One independently reconciled parity surface.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InventoryRow {
    pub id: InventoryId,
    pub kind: InventoryKind,
    pub upstream: UpstreamRef,
    pub noko: NokoRef,
    pub platforms: Vec<String>,
    pub scenarios: Vec<CaseId>,
    pub comparison: Comparison,
    pub difference: Option<DifferenceId>,
    pub wave: Wave,
}
