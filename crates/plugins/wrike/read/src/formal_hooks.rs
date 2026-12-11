//! Thin access to production validation for the formal harness.

use crate::ReadError;
use serde_json::{Map, Value};

pub fn validate_arguments(definition: &Value, args: &Map<String, Value>) -> Result<(), ReadError> {
    crate::resolvers::validate_arguments(definition, args)
}
