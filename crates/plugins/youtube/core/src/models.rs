//! Data API v3 resources and stable error kinds.
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

macro_rules! resource {
    ($name:ident) => {
        #[derive(Clone, Debug, Deserialize, Serialize)]
        pub struct $name {
            pub id: Option<String>,
            #[serde(flatten)]
            pub fields: BTreeMap<String, serde_json::Value>,
        }
    };
}
resource!(Subscription);
resource!(Video);
resource!(Channel);
resource!(PlaylistItem);
resource!(Caption);

/// Supported video visibility values.
#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum PrivacyStatus {
    Private,
    Public,
    Unlisted,
}

/// Stable categories emitted in a JSON-line failure.
#[derive(Clone, Copy, Debug, Serialize, Eq, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum ErrorKind {
    InvalidArgument,
    Configuration,
    Authentication,
    PermissionDenied,
    QuotaExceeded,
    RateLimited,
    NotFound,
    Provider,
}

#[derive(Serialize)]
struct ErrorLine<'a> {
    kind: ErrorKind,
    message: &'a str,
}

/// Render a single safe diagnostic as JSON; caller supplies already scrubbed text.
pub fn error_line(kind: ErrorKind, message: &str) -> Result<String, serde_json::Error> {
    serde_json::to_string(&ErrorLine { kind, message })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn resource_roundtrip_preserves_provider_fields() {
        let video: Video =
            serde_json::from_str(r#"{"id":"v","snippet":{"title":"test"}}"#).unwrap();
        assert_eq!(
            serde_json::to_value(video).unwrap()["snippet"]["title"],
            "test"
        );
        assert_eq!(
            error_line(ErrorKind::PermissionDenied, "no").unwrap(),
            r#"{"kind":"permissionDenied","message":"no"}"#
        );
    }
}
