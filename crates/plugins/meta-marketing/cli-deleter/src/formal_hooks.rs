//! Feature-gated access to typed deletion confirmation.

/// Parse and confirm a typed deletion using production validation.
pub fn typed_delete(args: &[String]) -> Result<(&'static str, &str), &'static str> {
    crate::typed_delete(args)
}
