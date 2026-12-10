use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Pinned executable and source provenance.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PinnedProduct {
    pub name: String,
    pub version: String,
    pub source_rev: String,
    pub inventory_rev: String,
    pub binary_path: PathBuf,
    pub sha256: String,
    pub platform: String,
}

/// A reviewed upstream change between the inventory and executable pins.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewedDrift {
    pub commit: String,
    pub disposition: String,
}

/// Baseline pins used to establish evidence provenance.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Baseline {
    pub noko: PinnedProduct,
    pub riela: PinnedProduct,
    #[serde(default)]
    pub companions: Vec<PinnedProduct>,
    pub toolchain: String,
    pub fixture_tree: String,
    #[serde(default)]
    pub reviewed_drift: Vec<ReviewedDrift>,
}
