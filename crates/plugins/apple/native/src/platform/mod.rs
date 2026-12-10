use crate::{NativeCapabilities, PermissionDomain, PermissionEntry, PermissionState};
use noko_plugin_apple_core::AppleError;
use noko_plugin_apple_osa::{OsaRunner, SystemOsaRunner};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
#[cfg(any(target_os = "macos", test, feature = "formal-hooks"))]
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
pub(crate) mod permissions;
#[cfg(any(target_os = "macos", test, feature = "formal-hooks"))]
#[cfg_attr(not(any(target_os = "macos", test)), allow(dead_code))]
mod scripts;

#[cfg(target_os = "macos")]
mod audio;
#[cfg(target_os = "macos")]
mod ax;
#[cfg(target_os = "macos")]
mod calendar;
#[cfg(target_os = "macos")]
mod contacts;
#[cfg(target_os = "macos")]
mod domains;

/// Read-only probe for the protected TCC database.
pub trait ProtectedPathProbe: Send + Sync {
    fn probe(&self, path: &Path) -> std::io::Result<()>;
}
/// Filesystem implementation of the protected path probe.
#[derive(Debug, Default)]
pub struct SystemProtectedPathProbe;
impl ProtectedPathProbe for SystemProtectedPathProbe {
    fn probe(&self, path: &Path) -> std::io::Result<()> {
        std::fs::File::open(path).map(|_| ())
    }
}
/// Platform implementation with injectable operating system boundaries.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub struct PlatformCapabilities {
    runner: Arc<dyn OsaRunner>,
    #[cfg(target_os = "macos")]
    process_runner: Arc<dyn noko_procrun::ProcessRunner>,
    home: Option<PathBuf>,
    probe_fs: Arc<dyn ProtectedPathProbe>,
}
impl PlatformCapabilities {
    #[must_use]
    pub fn with_runner(
        runner: Arc<dyn OsaRunner>,
        home: Option<PathBuf>,
        probe_fs: Arc<dyn ProtectedPathProbe>,
    ) -> Self {
        Self {
            runner,
            #[cfg(target_os = "macos")]
            process_runner: Arc::new(noko_procrun::SystemProcessRunner),
            home,
            probe_fs,
        }
    }
    #[cfg(target_os = "macos")]
    #[must_use]
    pub fn with_process_runner(mut self, runner: Arc<dyn noko_procrun::ProcessRunner>) -> Self {
        self.process_runner = runner;
        self
    }
}
impl Default for PlatformCapabilities {
    fn default() -> Self {
        Self::with_runner(
            Arc::new(SystemOsaRunner),
            None,
            Arc::new(SystemProtectedPathProbe),
        )
    }
}
impl dyn NativeCapabilities {
    #[must_use]
    pub fn default_platform() -> Box<dyn NativeCapabilities> {
        Box::new(PlatformCapabilities::default())
    }
    #[must_use]
    pub fn default_platform_with_home(home: PathBuf) -> Box<dyn NativeCapabilities> {
        Box::new(PlatformCapabilities::with_runner(
            Arc::new(SystemOsaRunner),
            Some(home),
            Arc::new(SystemProtectedPathProbe),
        ))
    }
}
impl NativeCapabilities for PlatformCapabilities {
    #[cfg(target_os = "macos")]
    fn calendar_sources(&self) -> Result<Vec<String>, AppleError> {
        self.sources()
    }
    #[cfg(target_os = "macos")]
    fn calendar_list(&self) -> Result<Vec<String>, AppleError> {
        self.calendars()
    }
    #[cfg(target_os = "macos")]
    fn calendar_events(
        &self,
        filter: &crate::CalendarFilter,
    ) -> Result<Vec<crate::CalendarEventDto>, AppleError> {
        self.events(filter)
    }
    #[cfg(target_os = "macos")]
    fn calendar_reminders(
        &self,
        filter: &crate::CalendarFilter,
    ) -> Result<Vec<crate::ReminderDto>, AppleError> {
        self.reminders(filter)
    }
    #[cfg(target_os = "macos")]
    fn calendar_save(
        &self,
        event: &crate::CalendarEventDto,
    ) -> Result<crate::CalendarEventDto, AppleError> {
        self.save_event(event)
    }
    #[cfg(target_os = "macos")]
    fn calendar_remove(&self, id: &str) -> Result<(), AppleError> {
        self.remove_event(id)
    }
    #[cfg(target_os = "macos")]
    fn calendar_save_reminder(
        &self,
        reminder: &crate::ReminderDto,
    ) -> Result<crate::ReminderDto, AppleError> {
        self.save_reminder(reminder)
    }
    #[cfg(target_os = "macos")]
    fn calendar_remove_reminder(&self, id: &str) -> Result<(), AppleError> {
        self.remove_reminder(id)
    }
    #[cfg(target_os = "macos")]
    fn contacts_search(&self, query: &str) -> Result<Vec<crate::ContactDto>, AppleError> {
        self.search_contacts(query)
    }
    #[cfg(target_os = "macos")]
    fn phone_action(
        &self,
        kind: crate::PhoneActionKind,
        target: &str,
    ) -> Result<crate::PhoneActionResult, AppleError> {
        self.action(kind, target)
    }
    #[cfg(target_os = "macos")]
    fn ax_snapshot(&self) -> Result<crate::AxNodeDto, AppleError> {
        self.snapshot()
    }
    #[cfg(target_os = "macos")]
    fn audio_devices(&self) -> Result<Vec<crate::AudioDeviceDto>, AppleError> {
        self.devices()
    }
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
        #[cfg(target_os = "macos")]
        {
            self.status()
        }
        #[cfg(not(target_os = "macos"))]
        {
            Err(AppleError::PlatformUnavailable)
        }
    }
    fn request_permission(&self, domain: &PermissionDomain) -> Result<PermissionState, AppleError> {
        #[cfg(target_os = "macos")]
        {
            self.request(domain)
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = domain;
            Err(AppleError::PlatformUnavailable)
        }
    }
}
