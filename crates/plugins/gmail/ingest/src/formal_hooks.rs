//! Feature-gated access to private ingest helpers.

use super::GmailCallError;

/// Validate an identifier using the production implementation.
pub fn valid_id(value: &str) -> Result<&str, GmailCallError> {
    super::valid_id(value)
}
