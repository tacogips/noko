#![forbid(unsafe_code)]
//! Consumer-side native capability boundary.

use noko_plugin_apple_core::AppleError;

/// Permission domain identifier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionDomain(pub String);
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionState {
    Granted,
    Denied,
    Undetermined,
    Unavailable,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionEntry {
    pub domain: PermissionDomain,
    pub state: PermissionState,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CalendarEventDto {
    pub id: String,
    pub title: String,
    pub start: String,
    pub end: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ReminderDto {
    pub id: String,
    pub title: String,
    pub completed: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CalendarFilter {
    pub source: Option<String>,
    pub start: Option<String>,
    pub end: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ContactDto {
    pub id: String,
    pub name: String,
    pub phone_numbers: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AudioDeviceDto {
    pub id: String,
    pub name: String,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AxNodeDto {
    pub role: String,
    pub title: String,
    pub children: Vec<AxNodeDto>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhoneActionKind {
    Place,
    Answer,
    Decline,
    End,
    Mute,
    Unmute,
    Hold,
    Resume,
}
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct PhoneActionResult {
    pub accepted: bool,
}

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
    #[cfg(target_os = "macos")]
    fn darwin_user_dir(&self) -> Result<std::path::PathBuf, AppleError> {
        std::thread::spawn(|| {
            use noko_procrun::{CommandSpec, ProcessRunner, SystemProcessRunner};
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| AppleError::NativeFailure)?;
            runtime.block_on(async {
                let mut spec = CommandSpec::new("/usr/bin/getconf");
                spec.args = vec!["DARWIN_USER_DIR".into()];
                spec.inherit_env = false;
                spec.stdout_limit = Some(4096);
                spec.stderr_limit = Some(4096);
                spec.output_limit = Some(8192);
                spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(5));
                let output = SystemProcessRunner
                    .run(spec, tokio_util::sync::CancellationToken::new())
                    .await
                    .map_err(|_| AppleError::NativeFailure)?;
                if output.exit_code != 0 || output.signaled || output.truncated {
                    return Err(AppleError::NativeFailure);
                }
                let value =
                    String::from_utf8(output.stdout).map_err(|_| AppleError::NativeFailure)?;
                let path = std::path::PathBuf::from(value.trim());
                if !path.is_absolute() {
                    return Err(AppleError::NativeFailure);
                }
                Ok(path)
            })
        })
        .join()
        .map_err(|_| AppleError::NativeFailure)?
    }
    fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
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

#[cfg(test)]
mod interface_tests {
    use super::*;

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
    #[test]
    fn default_platform_fails_closed() {
        assert_eq!(
            <dyn NativeCapabilities>::default_platform().permissions_status(),
            Err(AppleError::PlatformUnavailable)
        );
        let native = <dyn NativeCapabilities>::default_platform();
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
