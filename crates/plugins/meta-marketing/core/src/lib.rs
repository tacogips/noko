#![forbid(unsafe_code)]

mod query;
mod sanitize;
mod secure_file;
pub use query::GraphQuery;
pub use sanitize::sanitize_json;
pub use secure_file::SecureLocalFile;

use serde::de::{DeserializeSeed, Deserializer, Error, MapAccess, SeqAccess, Visitor};
use std::{collections::HashSet, fmt};

/// A validated API version such as `v21.0`.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ApiVersion(String);
impl ApiVersion {
    pub fn parse(value: &str) -> Result<Self, &'static str> {
        let (major, minor) = value
            .strip_prefix('v')
            .and_then(|s| s.split_once('.'))
            .ok_or("invalid API version")?;
        if major.is_empty()
            || minor.is_empty()
            || !major.bytes().all(|c| c.is_ascii_digit())
            || !minor.bytes().all(|c| c.is_ascii_digit())
        {
            return Err("invalid API version");
        }
        Ok(Self(value.to_owned()))
    }
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A relative Graph path composed exclusively of safe path segments.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct GraphPath(String);
impl GraphPath {
    pub fn parse(value: &str) -> Result<Self, &'static str> {
        fn object_id(value: &str) -> bool {
            !value.is_empty() && value.bytes().all(|c| c.is_ascii_digit())
        }
        let parts: Vec<_> = value.split('/').collect();
        let allowed = match parts.as_slice() {
            [id] => object_id(id) || id.strip_prefix("act_").is_some_and(object_id),
            ["me", "adaccounts"] => true,
            [id, "insights"] => object_id(id) || id.strip_prefix("act_").is_some_and(object_id),
            [account, edge] => {
                account.strip_prefix("act_").is_some_and(object_id)
                    && matches!(*edge, "campaigns" | "adsets" | "ads" | "adcreatives")
            }
            _ => false,
        };
        if !allowed {
            return Err("invalid Graph path");
        }
        Ok(Self(value.to_owned()))
    }
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Lowercase hexadecimal SHA-256 digest of input bytes.
#[must_use]
pub fn digest(input: &[u8]) -> String {
    use std::fmt::Write;
    let digest = ring::digest::digest(&ring::digest::SHA256, input);
    let mut result = String::with_capacity(64);
    for byte in digest.as_ref() {
        let _ = write!(result, "{byte:02x}");
    }
    result
}

/// Maximum accepted Graph response size.
pub const MAX_RESPONSE_BYTES: usize = 4 * 1024 * 1024;

/// Reject invalid JSON, oversize responses, and duplicate object keys at any depth.
pub fn validate_json(input: &[u8]) -> Result<(), serde_json::Error> {
    if input.len() > MAX_RESPONSE_BYTES {
        return Err(serde_json::Error::custom("response exceeds size limit"));
    }
    let mut deserializer = serde_json::Deserializer::from_slice(input);
    Unique.deserialize(&mut deserializer)?;
    deserializer.end()
}

struct Unique;
impl<'de> DeserializeSeed<'de> for Unique {
    type Value = ();
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        deserializer.deserialize_any(self)
    }
}
impl<'de> Visitor<'de> for Unique {
    type Value = ();
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("JSON with unique object keys")
    }
    fn visit_bool<E: Error>(self, _: bool) -> Result<(), E> {
        Ok(())
    }
    fn visit_i64<E: Error>(self, _: i64) -> Result<(), E> {
        Ok(())
    }
    fn visit_u64<E: Error>(self, _: u64) -> Result<(), E> {
        Ok(())
    }
    fn visit_f64<E: Error>(self, _: f64) -> Result<(), E> {
        Ok(())
    }
    fn visit_str<E: Error>(self, _: &str) -> Result<(), E> {
        Ok(())
    }
    fn visit_string<E: Error>(self, _: String) -> Result<(), E> {
        Ok(())
    }
    fn visit_none<E: Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_unit<E: Error>(self) -> Result<(), E> {
        Ok(())
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while seq.next_element_seed(Unique)?.is_some() {}
        Ok(())
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        let mut keys = HashSet::new();
        while let Some(key) = map.next_key::<String>()? {
            if !keys.insert(key) {
                return Err(A::Error::custom("duplicate object key"));
            }
            map.next_value_seed(Unique)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn graph_paths_match_reviewed_ads_routes() {
        for path in [
            "123",
            "act_123",
            "me/adaccounts",
            "act_123/campaigns",
            "123/insights",
        ] {
            assert!(GraphPath::parse(path).is_ok(), "{path}");
        }
        for path in [
            "oauth/access_token",
            "act_x/campaigns",
            "act_123/accounts",
            "123/insights/extra",
            "../123",
        ] {
            assert!(GraphPath::parse(path).is_err(), "{path}");
        }
    }
    #[test]
    fn rejects_nested_duplicate_and_accepts_distinct_objects() {
        assert!(validate_json(br#"{"a":[{"x":1,"x":2}]}"#).is_err());
        assert!(validate_json(br#"{"a":{"x":1},"b":{"x":2}}"#).is_ok());
        assert!(validate_json(br#"{"a":1} trailing"#).is_err());
    }
}
