#![forbid(unsafe_code)]
//! Phone capability services and audio session models.
use noko_plugin_apple_filestore as _;

mod audio;
pub use audio::*;

use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_native::{
    AudioDeviceDto, AxNodeDto, ContactDto, NativeCapabilities, PhoneActionKind, PhoneActionResult,
};

fn error(code: ErrorCode, message: &str) -> AppleError {
    AppleError::coded(code, message)
}

/// A phone service bound to explicitly supplied configuration and capabilities.
pub struct PhoneService<'a> {
    config: &'a AppleConfig,
    native: &'a dyn NativeCapabilities,
}
impl<'a> PhoneService<'a> {
    pub fn new(config: &'a AppleConfig, native: &'a dyn NativeCapabilities) -> Self {
        Self { config, native }
    }
    fn gate(&self) -> Result<(), AppleError> {
        if self.config.domains.phone_calls {
            Ok(())
        } else {
            Err(error(ErrorCode::DomainDisabled, "Phone calls are disabled"))
        }
    }
    /// Search contacts with a caller-specified limit bounded by configuration.
    pub fn contacts_search(
        &self,
        query: &str,
        limit: usize,
    ) -> Result<Vec<ContactDto>, AppleError> {
        self.gate()?;
        let bound = limit.min(self.config.limits.max_items as usize);
        if bound == 0 {
            return Ok(Vec::new());
        }
        let mut contacts = self.native.contacts_search(query)?;
        contacts.truncate(bound);
        Ok(contacts)
    }
    pub fn audio_devices(&self) -> Result<Vec<AudioDeviceDto>, AppleError> {
        self.gate()?;
        self.native.audio_devices()
    }
    pub fn ax_snapshot(&self) -> Result<AxNodeDto, AppleError> {
        self.gate()?;
        self.native.ax_snapshot()
    }
    /// Dispatch one action, without retrying an uncertain result.
    pub fn perform_action(
        &self,
        action: PhoneActionKind,
        target: &str,
    ) -> Result<PhoneActionResult, AppleError> {
        self.gate()?;
        self.native.phone_action(action, target).map_err(|err| {
            err.with_detail("writeOutcome", "unknown")
                .with_detail("retrySafe", "false")
                .with_detail("writeAttempts", "1")
        })
    }
}

/// Resolve an audio device by exact name first, then case-insensitive name.
pub fn resolve_audio_device<'a>(
    devices: &'a [AudioDeviceDto],
    preferred_name: &str,
) -> Result<&'a AudioDeviceDto, AppleError> {
    devices
        .iter()
        .find(|d| d.name == preferred_name)
        .or_else(|| {
            devices
                .iter()
                .find(|d| d.name.eq_ignore_ascii_case(preferred_name))
        })
        .ok_or_else(|| {
            error(
                ErrorCode::AudioDeviceUnavailable,
                "Audio device unavailable",
            )
        })
}
/// Validate a number and produce a Continuity URI.
pub fn build_tel_uri(number: &str) -> Result<String, AppleError> {
    if number.is_empty()
        || !number.bytes().any(|b| b.is_ascii_digit())
        || !number
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'+' | b'*' | b'#'))
        || number.bytes().enumerate().any(|(i, b)| b == b'+' && i != 0)
    {
        return Err(error(
            ErrorCode::InvalidArgument,
            "Invalid telephone number",
        ));
    }
    Ok(format!("tel:{number}"))
}
/// Validate a telephone URI.
pub fn validate_tel_uri(uri: &str) -> Result<(), AppleError> {
    let number = uri
        .strip_prefix("tel:")
        .ok_or_else(|| error(ErrorCode::InvalidArgument, "Invalid telephone URI"))?;
    build_tel_uri(number).map(|_| ())
}
fn labels(action: &PhoneActionKind) -> &'static [&'static str] {
    match action {
        PhoneActionKind::Place => &["Call", "発信"],
        PhoneActionKind::Answer => &["Answer", "応答"],
        PhoneActionKind::Decline => &["Decline", "拒否"],
        PhoneActionKind::End => &["End", "終了"],
        PhoneActionKind::Mute => &["Mute", "消音"],
        PhoneActionKind::Unmute => &["Unmute", "消音解除"],
        PhoneActionKind::Hold => &["Hold", "保留"],
        PhoneActionKind::Resume => &["Resume", "再開"],
    }
}
/// Locate a button only when both role and title match the requested action.
pub fn match_ax_button<'a>(
    snapshot: &'a AxNodeDto,
    action: &PhoneActionKind,
) -> Result<&'a AxNodeDto, AppleError> {
    fn find<'a>(node: &'a AxNodeDto, names: &[&str]) -> Option<&'a AxNodeDto> {
        if node.role == "AXButton" && names.contains(&node.title.as_str()) {
            return Some(node);
        }
        node.children.iter().find_map(|child| find(child, names))
    }
    find(snapshot, labels(action))
        .ok_or_else(|| error(ErrorCode::NotFound, "Phone control not found"))
}
