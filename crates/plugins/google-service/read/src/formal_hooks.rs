//! Feature-gated access to the production path-segment validator.

/// Validate a path segment using the production predicate.
pub fn valid(value: &str) -> bool {
    super::valid(value)
}
