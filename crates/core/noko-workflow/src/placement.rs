//! Cycle-free remote placement declarations.

use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use thiserror::Error;

/// Select a remote worker by optional ID and group constraints.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PlacementTarget {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
}
impl PlacementTarget {
    /// Match all supplied constraints against a worker.
    #[must_use]
    pub fn matches(&self, worker_id: &str, groups: &[String]) -> bool {
        self.worker_id
            .as_deref()
            .is_none_or(|expected| expected == worker_id)
            && self
                .group
                .as_ref()
                .is_none_or(|expected| groups.contains(expected))
    }
}

/// Remote worker placement and workspace-relative exported files.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Placement {
    pub target: PlacementTarget,
    pub workspace: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exports: Vec<String>,
}

/// Invalid remote placement declaration.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PlacementError {
    #[error("invalid placement name")]
    InvalidName,
    #[error("invalid placement export paths")]
    InvalidExports,
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 256
        && name.trim() == name
        && !name.chars().any(char::is_control)
}

/// Validate names and unique, bounded workspace-relative export paths.
pub fn validate_placement(placement: &Placement) -> Result<(), PlacementError> {
    if !valid_name(&placement.workspace)
        || placement
            .target
            .worker_id
            .as_deref()
            .is_some_and(|name| !valid_name(name))
        || placement
            .target
            .group
            .as_deref()
            .is_some_and(|name| !valid_name(name))
    {
        return Err(PlacementError::InvalidName);
    }
    if placement.exports.len() > 16 {
        return Err(PlacementError::InvalidExports);
    }
    let mut seen = BTreeSet::new();
    for path in &placement.exports {
        if path.is_empty()
            || path.len() > 256
            || path.contains('\\')
            || path.chars().any(char::is_control)
            || path.split('/').any(|part| matches!(part, "" | "." | ".."))
            || !seen.insert(path)
        {
            return Err(PlacementError::InvalidExports);
        }
    }
    Ok(())
}

/// A present placement declares remote execution; absence selects local execution.
#[must_use]
pub fn is_remote(placement: Option<&Placement>) -> bool {
    placement.is_some()
}
/// An absent placement selects local execution.
#[must_use]
pub fn is_local(placement: Option<&Placement>) -> bool {
    placement.is_none()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn placement_validates_names_exports_and_target_matching() {
        let mut placement = Placement {
            target: PlacementTarget {
                worker_id: Some("worker-a".into()),
                group: Some("gpu".into()),
            },
            workspace: "project".into(),
            exports: vec!["src/main.rs".into()],
        };
        assert!(validate_placement(&placement).is_ok());
        assert!(placement.target.matches("worker-a", &["gpu".into()]));
        assert!(!placement.target.matches("worker-b", &["gpu".into()]));
        placement.exports.push("../secret".into());
        assert_eq!(
            validate_placement(&placement),
            Err(PlacementError::InvalidExports)
        );
    }
}
