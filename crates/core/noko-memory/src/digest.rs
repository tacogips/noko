//! Canonical JSON and SHA-256 helpers shared by memory stores.

use serde_json::{Map, Value};

/// Serialize JSON with every object ordered by key.
pub fn canonical_json(value: &Value) -> Result<Vec<u8>, serde_json::Error> {
    fn ordered(value: &Value) -> Value {
        match value {
            Value::Object(object) => {
                let mut entries: Vec<_> = object.iter().collect();
                entries.sort_unstable_by(|a, b| a.0.cmp(b.0));
                let mut result = Map::new();
                for (key, value) in entries {
                    result.insert(key.clone(), ordered(value));
                }
                Value::Object(result)
            }
            Value::Array(array) => Value::Array(array.iter().map(ordered).collect()),
            _ => value.clone(),
        }
    }
    serde_json::to_vec(&ordered(value))
}

/// Return the lowercase hexadecimal SHA-256 digest of the input bytes.
#[must_use]
pub fn sha256_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = ring::digest::digest(&ring::digest::SHA256, bytes);
    let mut output = String::with_capacity(64);
    for &byte in digest.as_ref() {
        output.push(char::from(HEX[usize::from(byte >> 4)]));
        output.push(char::from(HEX[usize::from(byte & 15)]));
    }
    output
}
