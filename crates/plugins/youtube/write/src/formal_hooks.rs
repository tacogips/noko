//! Feature-gated access to upload chunk decisions.

/// Check whether a non-final chunk response permits continuing.
#[must_use]
pub fn chunk_can_continue(status: u16, range: Option<&str>, expected_range: &str) -> bool {
    crate::upload::chunk_can_continue(status, range, expected_range)
}
