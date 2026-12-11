#![forbid(unsafe_code)]

mod error;
pub use error::{EncodeSecretError, Encoder, ErrorCode};

/// Operating systems relevant to Apple capabilities.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TargetOs {
    Macos,
    Linux,
    Other,
}

/// The privilege tier of an Apple executable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppleRole {
    Full,
    Reader,
}

/// Whether an operation needs a macOS native service.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppleCapabilityKind {
    EventKit,
    Notifications,
    Accessibility,
    PhoneAudio,
    LiveNotesMail,
    PureSchemaValidation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GateResult {
    Allowed,
    PlatformUnavailable,
}

/// Evaluate native capability access independently of the running platform.
#[must_use]
pub fn evaluate_platform_gate(os: TargetOs, capability: AppleCapabilityKind) -> GateResult {
    if os == TargetOs::Macos || capability == AppleCapabilityKind::PureSchemaValidation {
        GateResult::Allowed
    } else {
        GateResult::PlatformUnavailable
    }
}

/// Proof available about a failed write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AppleWriteFailure {
    pub definitely_not_dispatched: bool,
    pub transient: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AppleError {
    #[error("Apple native capabilities are unavailable on this platform")]
    PlatformUnavailable,
    #[error("Apple native helper failed")]
    NativeFailure,
    #[error("Apple is excluded from workflow plugins by D16")]
    ExcludedByD16,
    #[error("{message}")]
    Coded {
        code: ErrorCode,
        message: String,
        details: std::collections::BTreeMap<String, String>,
    },
}

#[must_use]
pub fn is_apple_workflow_id(id: &str) -> bool {
    id.starts_with("noko/apple-") || id.starts_with("riela/apple-gateway-")
}

pub fn validate_workflow_plugin_manifest(plugin_id: &str) -> Result<(), AppleError> {
    if plugin_id == "apple" {
        Err(AppleError::ExcludedByD16)
    } else {
        Ok(())
    }
}

pub fn resolve_workflow_plugin_id(id: &str) -> Result<&str, AppleError> {
    if is_apple_workflow_id(id) {
        Err(AppleError::ExcludedByD16)
    } else {
        Ok(id)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppleOpKind {
    Query,
    Mutation,
    HiddenPhoneAudio,
}

#[must_use]
pub fn authorize_apple_op(role: AppleRole, op: AppleOpKind) -> bool {
    role == AppleRole::Full || op == AppleOpKind::Query
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn platform_and_workflow_gates_match_policy() {
        assert_eq!(
            validate_workflow_plugin_manifest("apple"),
            Err(AppleError::ExcludedByD16)
        );
        for id in ["noko/apple-notes", "riela/apple-gateway-read"] {
            assert_eq!(
                resolve_workflow_plugin_id(id),
                Err(AppleError::ExcludedByD16)
            );
        }
        assert_eq!(
            evaluate_platform_gate(TargetOs::Linux, AppleCapabilityKind::EventKit),
            GateResult::PlatformUnavailable
        );
        assert_eq!(
            evaluate_platform_gate(TargetOs::Linux, AppleCapabilityKind::PureSchemaValidation),
            GateResult::Allowed
        );
        assert!(!authorize_apple_op(
            AppleRole::Reader,
            AppleOpKind::Mutation
        ));
        assert!(!authorize_apple_op(
            AppleRole::Reader,
            AppleOpKind::HiddenPhoneAudio
        ));
        assert!(authorize_apple_op(AppleRole::Reader, AppleOpKind::Query));
    }
}
