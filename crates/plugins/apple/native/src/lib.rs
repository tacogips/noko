#![forbid(unsafe_code)]
//! Consumer-side native capability boundary.
mod capabilities;
mod dto;
mod platform;
pub use capabilities::NativeCapabilities;
pub use dto::*;
pub use platform::{PlatformCapabilities, ProtectedPathProbe, SystemProtectedPathProbe};

#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

#[cfg(test)]
mod interface_tests {
    use super::*;
    use noko_plugin_apple_core::AppleError;

    struct FakePermissions;

    impl NativeCapabilities for FakePermissions {
        fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
            Ok(vec![PermissionEntry {
                domain: PermissionDomain("calendar".into()),
                state: PermissionState::Granted,
            }])
        }
    }

    #[test]
    fn permission_status_returns_entries_through_trait_object() {
        let native: &dyn NativeCapabilities = &FakePermissions;
        assert_eq!(
            native.permissions_status().unwrap()[0].state,
            PermissionState::Granted
        );
    }
}

#[cfg(all(test, not(target_os = "macos")))]
mod tests {
    use super::*;
    use noko_plugin_apple_core::AppleError;
    #[test]
    fn default_platform_fails_closed() {
        assert_eq!(
            <dyn NativeCapabilities>::default_platform().permissions_status(),
            Err(AppleError::PlatformUnavailable)
        );
        let native = <dyn NativeCapabilities>::default_platform();
        assert_eq!(
            native.request_permission(&PermissionDomain("calendar".into())),
            Err(AppleError::PlatformUnavailable)
        );
        assert_eq!(
            native.calendar_sources(),
            Err(AppleError::PlatformUnavailable)
        );
        assert_eq!(native.audio_devices(), Err(AppleError::PlatformUnavailable));
        assert_eq!(
            native.calendar_save_reminder(&ReminderDto::default()),
            Err(AppleError::PlatformUnavailable)
        );
        assert_eq!(
            native.calendar_remove_reminder("id"),
            Err(AppleError::PlatformUnavailable)
        );
        assert_eq!(
            native.darwin_user_dir(),
            Err(AppleError::PlatformUnavailable)
        );
    }
}
