#![forbid(unsafe_code)]
//! Consumer-side native capability boundary.

use noko_plugin_apple_core::AppleError;

/// Permission status is provided by an injectable native adapter.
pub trait NativeCapabilities: Send + Sync {
    /// Query permissions without requesting access.
    fn permissions_status(&self) -> Result<(), AppleError>;
}

/// Default platform adapter. Native permission probes are not yet wired.
#[derive(Debug, Default)]
pub struct PlatformCapabilities;

impl dyn NativeCapabilities {
    /// Construct the default platform capability adapter.
    #[must_use]
    pub fn default_platform() -> Box<dyn NativeCapabilities> {
        Box::new(PlatformCapabilities)
    }
}

impl NativeCapabilities for PlatformCapabilities {
    fn permissions_status(&self) -> Result<(), AppleError> {
        #[cfg(not(target_os = "macos"))]
        {
            Err(AppleError::PlatformUnavailable)
        }
        #[cfg(target_os = "macos")]
        {
            Err(AppleError::NativeFailure)
        }
    }
}

#[cfg(all(test, not(target_os = "macos")))]
mod tests {
    use super::*;
    #[test]
    fn default_platform_fails_closed() {
        assert_eq!(
            <dyn NativeCapabilities>::default_platform().permissions_status(),
            Err(AppleError::PlatformUnavailable)
        );
    }
}
