//! Feature-gated access to private mailbox helpers.

use super::GmailCallError;
use http::Method;
use serde_json::{Map, Value};

/// Validate and collect identifiers using the production implementation.
pub fn ids(
    args: &Map<String, Value>,
    key: &str,
    max: usize,
    required: bool,
) -> Result<Vec<String>, GmailCallError> {
    super::ids(args, key, max, required)
}

/// Check the production confirmation requirement.
pub fn confirm(args: &Map<String, Value>) -> Result<(), GmailCallError> {
    super::confirm(args)
}

/// Test whether a label is a system label.
pub fn system_label(id: &str) -> bool {
    super::system_label(id)
}

/// Construct a validated request using the production planner.
pub fn plan_segments(
    name: &str,
    args: &Map<String, Value>,
) -> Result<(Method, Vec<String>, Option<Value>), GmailCallError> {
    super::plan_segments(name, args)
}
