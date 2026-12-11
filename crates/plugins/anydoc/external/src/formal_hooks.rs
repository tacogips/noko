//! Narrow access to external converter admission for the formal harness.

/// Checks the converter version response using the production validator.
pub fn valid_version(input: &str) -> bool {
    crate::valid_version(input)
}

#[cfg(test)]
mod tests {
    use super::valid_version;

    #[test]
    fn validates_matching_nonempty_versions() {
        assert!(valid_version("1.2.3 (anydoc 1.2.3)\n"));
        assert!(!valid_version("1.2.3 (anydoc 1.2.4)"));
        assert!(!valid_version(" (anydoc )"));
        assert!(!valid_version("1 2 (anydoc 1 2)"));
    }
}
