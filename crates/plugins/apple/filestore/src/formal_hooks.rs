//! Narrow access to filesystem path translation for the formal oracle.

/// Apply the platform-specific filesystem path translation.
#[must_use]
pub fn filesystem_path(path: &std::path::Path) -> std::path::PathBuf {
    crate::filesystem_path(path)
}
