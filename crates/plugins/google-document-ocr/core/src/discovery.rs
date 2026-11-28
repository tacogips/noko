//! Verbatim Document AI discovery documents and their integrity checks.

use ring::digest::{SHA256, digest};

/// Supported Document AI discovery versions.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryVersion {
    /// Stable API.
    V1,
    /// Beta API.
    V1beta3,
}

impl DiscoveryVersion {
    /// Returns the original discovery document without reserialization.
    #[must_use]
    pub const fn raw(self) -> &'static str {
        match self {
            Self::V1 => include_str!("discovery/documentai-v1.json"),
            Self::V1beta3 => include_str!("discovery/documentai-v1beta3.json"),
        }
    }

    /// Checks the raw document bytes against the version's pinned digest.
    #[must_use]
    pub fn verify(self, raw: &[u8]) -> bool {
        let expected: [u8; 32] = match self {
            Self::V1 => [
                0xf2, 0xce, 0x36, 0x98, 0x60, 0x4c, 0x00, 0xf1, 0x03, 0xec, 0x83, 0xd5, 0xbe, 0xb4,
                0xd5, 0x7b, 0xf0, 0xdd, 0xb2, 0x2e, 0x8e, 0xfb, 0xa5, 0x7a, 0xcc, 0x39, 0x4c, 0xd6,
                0x21, 0xab, 0x63, 0xf2,
            ],
            Self::V1beta3 => [
                0x3c, 0xe0, 0xf8, 0xfa, 0x8d, 0x5b, 0x57, 0xe2, 0xcf, 0x9d, 0x84, 0xd4, 0xab, 0xde,
                0x86, 0xdb, 0x74, 0x7b, 0x3d, 0xee, 0xbd, 0xa1, 0x66, 0x2b, 0x9a, 0x2a, 0x20, 0x44,
                0x59, 0xbe, 0xa6, 0x6a,
            ],
        };
        digest(&SHA256, raw).as_ref() == expected
    }
}

#[cfg(test)]
mod tests {
    use super::DiscoveryVersion;
    use serde_json::Value;

    fn method_count(value: &Value) -> usize {
        let Some(object) = value.as_object() else {
            return 0;
        };
        let methods = object
            .get("methods")
            .and_then(Value::as_object)
            .map_or(0, serde_json::Map::len);
        methods
            + object
                .get("resources")
                .and_then(Value::as_object)
                .map_or(0, |resources| resources.values().map(method_count).sum())
    }

    #[test]
    fn pinned_documents_are_intact_and_have_expected_methods() {
        for (version, expected) in [(DiscoveryVersion::V1, 42), (DiscoveryVersion::V1beta3, 48)] {
            let raw = version.raw();
            assert!(version.verify(raw.as_bytes()));
            let json: Value = serde_json::from_str(raw).expect("valid discovery JSON");
            assert_eq!(method_count(&json), expected);
            let mut tampered = raw.as_bytes().to_vec();
            tampered.push(b' ');
            assert!(!version.verify(&tampered));
            let json: Value = serde_json::from_slice(&tampered).expect("valid tampered JSON");
            assert_eq!(method_count(&json), expected);
        }
    }
}
