//! Feature-gated access to collection limit decisions.

/// Apply the production request counter and limit check.
pub fn check_request_limit(requests: &mut usize, max: usize) -> Result<(), crate::ReadError> {
    crate::collect::check_request_limit(requests, max)
}
