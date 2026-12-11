//! Narrow access to existing audio byte accounting.
use noko_plugin_apple_core::AppleError;
use std::path::Path;
/// Count the bytes used by an existing listener session.
pub fn listener_existing_bytes(root: &Path) -> Result<u64, AppleError> {
    crate::audiocmd::listener_existing_bytes(root)
}

/// Exercise the directory creation used by audio sessions.
pub fn create_audio_dir(path: &Path) -> Result<(), AppleError> {
    crate::audiocmd::create_audio_dir(path)
}
