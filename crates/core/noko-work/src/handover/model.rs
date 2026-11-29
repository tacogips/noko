//! Handover packet wire envelope and digest.
use ring::digest::{SHA256, digest};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const ACCEPTED_OUTPUT_MAX_BYTES: usize = 32 * 1024;
pub const RESPONSE_EXCERPT_MAX_BYTES: usize = 4 * 1024;
pub const HISTORY_MAX_BYTES: usize = 2 * 1024 * 1024;
pub const VARIABLES_MAX_BYTES: usize = 256 * 1024;
pub const BRIEF_MAX_BYTES: usize = 64 * 1024;
pub const PACKET_MAX_BYTES: usize = 4 * 1024 * 1024;
pub const PROGRESS_NOTE_MAX_BYTES: usize = 8 * 1024;
pub const ARTIFACT_MAX_FILES: usize = 16;
pub const ARTIFACT_MAX_BYTES: usize = 512 * 1024;

/// Handover contract. Additional contract properties remain in the wire envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoverContract {
    pub guard_policy: Value,
    #[serde(flatten)]
    pub properties: Map<String, Value>,
}

/// Digest-sealed handover envelope. Callers must supply millisecond UTC timestamp strings.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoverPacket {
    pub version: u32,
    pub contract: HandoverContract,
    pub sinks: Vec<Value>,
    pub digest: String,
    #[serde(flatten)]
    pub properties: Map<String, Value>,
}

impl HandoverPacket {
    /// Create an unsealed version-one envelope.
    #[must_use]
    pub fn new(contract: HandoverContract) -> Self {
        Self {
            version: 1,
            contract,
            sinks: Vec::new(),
            digest: String::new(),
            properties: Map::new(),
        }
    }

    /// Hash canonical compact JSON after clearing sink references and the digest.
    pub fn canonical_digest(&self) -> Result<String, serde_json::Error> {
        if self.version != 1
            || ["version", "contract", "sinks", "digest"]
                .iter()
                .any(|key| self.properties.contains_key(*key))
            || self.contract.properties.contains_key("guardPolicy")
        {
            return Err(serde::ser::Error::custom("invalid handover envelope"));
        }
        let mut copy = self.clone();
        copy.sinks.clear();
        copy.digest.clear();
        let value = serde_json::to_value(copy)?;
        let mut encoded = String::new();
        canonical_json(&value, &mut encoded)?;
        let bytes = digest(&SHA256, encoded.as_bytes());
        Ok(bytes
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect())
    }

    /// Return a packet carrying its canonical digest.
    pub fn sealed(&self) -> Result<Self, serde_json::Error> {
        let mut packet = self.clone();
        packet.digest = packet.canonical_digest()?;
        Ok(packet)
    }
}

fn canonical_json(value: &Value, output: &mut String) -> Result<(), serde_json::Error> {
    match value {
        Value::Array(values) => {
            output.push('[');
            for (index, value) in values.iter().enumerate() {
                if index != 0 {
                    output.push(',');
                }
                canonical_json(value, output)?;
            }
            output.push(']');
        }
        Value::Object(values) => {
            output.push('{');
            let mut keys: Vec<_> = values.keys().collect();
            keys.sort_unstable_by(|a, b| a.as_bytes().cmp(b.as_bytes()));
            for (index, key) in keys.into_iter().enumerate() {
                if index != 0 {
                    output.push(',');
                }
                output.push_str(&serde_json::to_string(key)?);
                output.push(':');
                canonical_json(&values[key], output)?;
            }
            output.push('}');
        }
        _ => output.push_str(&serde_json::to_string(value)?),
    }
    Ok(())
}
