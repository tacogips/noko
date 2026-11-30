//! Routine configuration helpers.

use noko_routine::{OverlapSettings, resolve_overlap};
use serde_json::{Map, Value};

/// Invalid binding or overlap settings.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidOverlap;

/// Update only the three overlap keys of a binding, preserving all other keys.
///
/// Invalid settings leave the binding untouched. `None` values remove their keys.
pub fn set_overlap_policy(
    binding: &mut Value,
    settings: &OverlapSettings,
) -> Result<(), InvalidOverlap> {
    let mut validation = settings.clone();
    if validation.policy.is_none() {
        validation.policy = Some("skip".into());
    }
    resolve_overlap(Some(&validation), None).map_err(|_| InvalidOverlap)?;
    let object = binding.as_object_mut().ok_or(InvalidOverlap)?;
    set_optional(
        object,
        "overlapPolicy",
        settings.policy.as_ref().map(|v| Value::String(v.clone())),
    );
    set_optional(
        object,
        "maxQueuedRuns",
        settings.max_queued_runs.map(Value::from),
    );
    set_optional(
        object,
        "maxConcurrentRuns",
        settings.max_concurrent_runs.map(Value::from),
    );
    Ok(())
}

fn set_optional(object: &mut Map<String, Value>, key: &str, value: Option<Value>) {
    if let Some(value) = value {
        object.insert(key.to_owned(), value);
    } else {
        object.remove(key);
    }
}

mod service;
pub use service::*;
