//! Compile-time build metadata.

/// Metadata embedded in the binary at build time.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BuildInfo {
    pub version: &'static str,
    pub git_commit: Option<&'static str>,
    pub target: &'static str,
    pub runtime: &'static str,
}

/// Returns the metadata for this build.
#[must_use]
pub const fn build_info() -> BuildInfo {
    let commit = env!("NOKO_BUILD_GIT_COMMIT");
    BuildInfo {
        version: env!("NOKO_BUILD_VERSION"),
        git_commit: if commit.is_empty() {
            None
        } else {
            Some(commit)
        },
        target: env!("NOKO_BUILD_TARGET"),
        runtime: "rust",
    }
}

/// Formats a version string for a binary.
#[must_use]
pub fn format_version(binary_name: &str) -> String {
    let info = build_info();
    match info.git_commit {
        Some(commit) => format!(
            "{binary_name} {} ({}, {}, {commit})",
            info.version, info.target, info.runtime
        ),
        None => format!(
            "{binary_name} {} ({}, {})",
            info.version, info.target, info.runtime
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn metadata_matches_version_and_format() {
        let info = build_info();
        assert_eq!(info.version, include_str!("../../../../VERSION").trim());
        assert_eq!(info.runtime, "rust");
        let formatted = format_version("noko");
        assert!(formatted.contains(info.version));
        assert!(formatted.contains(info.target));
        assert!(!formatted.to_ascii_lowercase().contains("gateway"));
    }
}
