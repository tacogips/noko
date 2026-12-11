//! Feature-gated access to write admission for the formal harness.

/// Test identifier admission through the social operation constructor.
#[must_use]
pub fn valid_id(value: &str) -> bool {
    super::social::SocialOperation::new("likePost", value.to_owned()).is_ok()
}
