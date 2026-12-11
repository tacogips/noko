//! Feature-gated access to CLI path validation.

/// Resolve a reader operation using production argument validation.
pub fn ads_path(args: &[String]) -> Result<(&'static str, String), &'static str> {
    crate::ads_path(args)
}
