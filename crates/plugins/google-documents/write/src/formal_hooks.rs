//! Test-only access to resumable upload validation.

use crate::upload::UploadError;

/// Validate a resumable upload session URL.
pub fn validate_session(value: &str) -> Result<url::Url, UploadError> {
    crate::upload::validate_session(value)
}

/// Parse the provider acknowledgement using the production implementation.
pub fn next_offset(range: Option<&str>, offset: usize, total: usize) -> Result<usize, UploadError> {
    crate::upload::next_offset(range, offset, total)
}
