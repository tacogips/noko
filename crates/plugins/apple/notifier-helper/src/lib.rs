#![forbid(unsafe_code)]

//! Notification helper protocol and discovery. Ad-hoc signing can change the
//! application's identity and reset previously granted macOS permissions.

pub mod bundle;

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// TCC usage descriptions embedded in the standalone executable's bundle.
pub const APPLE_INFO_PLIST: &str = include_str!("../assets/NokoAppleInfo.plist.tmpl");
/// Bundle metadata for the notifier application.
pub const NOTIFIER_INFO_PLIST: &str = include_str!("../assets/NokoAppleNotifierInfo.plist.tmpl");
/// Source for the notifier application.
pub const NOTIFIER_SWIFT_SOURCE: &str = include_str!("../assets/NokoAppleNotifier.swift");
/// Wire protocol version supported by the notifier helper.
pub const PROTOCOL_VERSION: u32 = 1;

/// A protocol request; operation-specific arguments use the upstream JSON names.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub protocol_version: u32,
    pub operation: Operation,
    #[serde(flatten)]
    pub arguments: serde_json::Map<String, Value>,
}

/// Supported notification operations.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Operation {
    Post,
    List,
    Dismiss,
    DismissAll,
    Settings,
}

/// A response envelope from the helper.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Response {
    pub protocol_version: u32,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<Value>,
}

/// Reject unsupported protocol versions before consuming a response.
pub fn decode_response(bytes: &[u8]) -> Result<Response, DecodeError> {
    let response: Response = serde_json::from_slice(bytes).map_err(DecodeError::Json)?;
    if response.protocol_version != PROTOCOL_VERSION {
        return Err(DecodeError::UnsupportedVersion(response.protocol_version));
    }
    Ok(response)
}

/// Errors parsing a helper response.
#[derive(Debug, thiserror::Error)]
pub enum DecodeError {
    #[error("invalid notification helper JSON: {0}")]
    Json(#[source] serde_json::Error),
    #[error("unsupported notification helper protocol version: {0}")]
    UnsupportedVersion(u32),
}

/// Candidate bundle paths in priority order. The caller checks for existence.
/// The explicit path is used verbatim and all remaining inputs are injected.
#[must_use]
pub fn helper_candidates(configured: Option<&Path>, prefix: &Path, home: &Path) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(path) = configured.filter(|path| !path.as_os_str().is_empty()) {
        candidates.push(path.to_path_buf());
    }
    for directory in [
        prefix.join("libexec"),
        PathBuf::from("/Applications"),
        home.join("Applications"),
    ] {
        candidates.push(directory.join("NokoAppleNotifier.app"));
        candidates.push(directory.join("AppleGatewayNotifier.app"));
    }
    candidates
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notifier_assets_are_embedded() {
        for value in [
            "com.tacogips.noko-apple.notifier",
            "NokoAppleNotifier",
            "CFBundleExecutable",
            "CFBundlePackageType",
            "APPL",
            "LSUIElement",
            "<true/>",
            "0.1.0",
        ] {
            assert!(NOTIFIER_INFO_PLIST.contains(value), "missing {value}");
        }
        assert!(!NOTIFIER_INFO_PLIST.to_ascii_lowercase().contains("gateway"));
        assert!(NOTIFIER_SWIFT_SOURCE.contains("--protocol-check"));
    }

    #[test]
    fn plist_contains_all_required_privacy_keys() {
        for key in [
            "NSAppleEventsUsageDescription",
            "NSContactsUsageDescription",
            "NSCalendarsFullAccessUsageDescription",
            "NSCalendarsUsageDescription",
            "NSRemindersFullAccessUsageDescription",
            "NSRemindersUsageDescription",
            "NSMicrophoneUsageDescription",
            "com.tacogips.noko-apple",
        ] {
            assert!(APPLE_INFO_PLIST.contains(key), "missing {key}");
        }
        assert!(!APPLE_INFO_PLIST.to_ascii_lowercase().contains("gateway"));
    }

    #[test]
    fn helper_discovery_obeys_priority() {
        let paths = helper_candidates(
            Some(Path::new("/custom/helper.app")),
            Path::new("/prefix"),
            Path::new("/home/user"),
        );
        assert_eq!(paths[0], Path::new("/custom/helper.app"));
        assert_eq!(paths[1], Path::new("/prefix/libexec/NokoAppleNotifier.app"));
        assert_eq!(
            paths[2],
            Path::new("/prefix/libexec/AppleGatewayNotifier.app")
        );
        assert_eq!(paths[3], Path::new("/Applications/NokoAppleNotifier.app"));
        assert_eq!(
            paths[5],
            Path::new("/home/user/Applications/NokoAppleNotifier.app")
        );
    }

    #[test]
    fn codec_preserves_protocol_names_and_rejects_other_versions() {
        let request = Request {
            protocol_version: 1,
            operation: Operation::DismissAll,
            arguments: Default::default(),
        };
        let encoded = serde_json::to_value(request).unwrap();
        assert_eq!(encoded["protocolVersion"], 1);
        assert_eq!(encoded["operation"], "dismissAll");
        assert!(decode_response(br#"{"protocolVersion":1,"ok":true}"#).is_ok());
        assert!(matches!(
            decode_response(br#"{"protocolVersion":2,"ok":true}"#),
            Err(DecodeError::UnsupportedVersion(2))
        ));
    }
}
