use crate::dto::*;
use noko_plugin_apple_core::AppleError;

fn unavailable<T>() -> Result<T, AppleError> {
    #[cfg(not(target_os = "macos"))]
    {
        Err(AppleError::PlatformUnavailable)
    }
    #[cfg(target_os = "macos")]
    {
        Err(AppleError::NativeFailure)
    }
}

/// Permission status is provided by an injectable native adapter.
pub trait NativeCapabilities: Send + Sync {
    /// Query permissions without requesting access.
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError>;
    fn request_permission(
        &self,
        _domain: &PermissionDomain,
    ) -> Result<PermissionState, AppleError> {
        unavailable()
    }
    fn calendar_sources(&self) -> Result<Vec<String>, AppleError> {
        unavailable()
    }
    fn calendar_list(&self) -> Result<Vec<String>, AppleError> {
        unavailable()
    }
    fn calendar_events(
        &self,
        _filter: &CalendarFilter,
    ) -> Result<Vec<CalendarEventDto>, AppleError> {
        unavailable()
    }
    fn calendar_reminders(&self, _filter: &CalendarFilter) -> Result<Vec<ReminderDto>, AppleError> {
        unavailable()
    }
    fn calendar_save(&self, _event: &CalendarEventDto) -> Result<CalendarEventDto, AppleError> {
        unavailable()
    }
    fn calendar_remove(&self, _id: &str) -> Result<(), AppleError> {
        unavailable()
    }
    fn calendar_save_reminder(&self, _reminder: &ReminderDto) -> Result<ReminderDto, AppleError> {
        unavailable()
    }
    fn calendar_remove_reminder(&self, _id: &str) -> Result<(), AppleError> {
        unavailable()
    }
    fn contacts_search(&self, _query: &str) -> Result<Vec<ContactDto>, AppleError> {
        unavailable()
    }
    fn phone_action(
        &self,
        _action: PhoneActionKind,
        _target: &str,
    ) -> Result<PhoneActionResult, AppleError> {
        unavailable()
    }
    fn ax_snapshot(&self) -> Result<AxNodeDto, AppleError> {
        unavailable()
    }
    fn audio_devices(&self) -> Result<Vec<AudioDeviceDto>, AppleError> {
        unavailable()
    }
    fn darwin_user_dir(&self) -> Result<std::path::PathBuf, AppleError> {
        unavailable()
    }
}
