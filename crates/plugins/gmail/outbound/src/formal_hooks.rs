//! Feature-gated access to private validation helpers.

use super::MailError;

/// Test a header with the production predicate.
pub fn valid_header(value: &str) -> bool {
    super::valid_header(value)
}

/// Validate a nonempty ASCII header using the production validator.
pub fn validate_ascii(value: &str) -> Result<(), MailError> {
    super::validate_ascii(value)
}
