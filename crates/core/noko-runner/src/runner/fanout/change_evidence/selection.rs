//! Per-item selection resolution.

use noko_workflow::fanout::FanoutChangeTracking;
use serde_json::Value;

use super::{FailureCode, SnapshotFailure};

/// Paths one fanout branch asks to have observed.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Selection {
    pub paths: Vec<String>,
    pub artifact_roots: Vec<String>,
}

fn invalid(reason: &str) -> SnapshotFailure {
    SnapshotFailure::new(FailureCode::InvalidOutput, reason)
}

fn strings(values: &[Value], reason: &str) -> Result<Vec<String>, SnapshotFailure> {
    values
        .iter()
        .map(|value| {
            value
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| invalid(reason))
        })
        .collect()
}

/// Resolve one item's tracking selection. `pathsFrom` must resolve to an array
/// of strings. An absent or null artifact pointer target means no artifact
/// roots. Path safety and limits are enforced at capture time.
///
/// # Errors
/// Returns `invalid_output` when a pointer target has the wrong shape.
pub fn resolve_selection(
    item: &Value,
    tracking: &FanoutChangeTracking,
) -> Result<Selection, SnapshotFailure> {
    let values = item
        .pointer(&tracking.paths_from)
        .and_then(Value::as_array)
        .ok_or_else(|| invalid("fanout changeTracking.pathsFrom must resolve to an array"))?;
    let paths = strings(values, "fanout changeTracking paths must be strings")?;
    let resolved = tracking
        .artifact_roots_from
        .as_deref()
        .and_then(|pointer| item.pointer(pointer))
        .filter(|value| !value.is_null());
    let artifact_roots = match resolved {
        None => Vec::new(),
        Some(value) => {
            let values = value.as_array().ok_or_else(|| {
                invalid("fanout changeTracking.artifactRootsFrom must resolve to an array")
            })?;
            strings(
                values,
                "fanout changeTracking artifact roots must be strings",
            )?
        }
    };
    Ok(Selection {
        paths,
        artifact_roots,
    })
}
