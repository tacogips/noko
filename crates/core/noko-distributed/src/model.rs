//! Durable job and lease wire models.
use chrono::{DateTime, Utc};
use noko_workflow::{
    model::{NodeKind, PluginId},
    placement::Placement,
    plugin::AuthorizedPluginTarget,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Controller job lifecycle; terminal states are absorbing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum JobStatus {
    Queued,
    Leased,
    Succeeded,
    Failed,
    Cancelled,
    Lost,
}
impl JobStatus {
    #[must_use]
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Succeeded | Self::Failed | Self::Cancelled | Self::Lost
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Lease {
    pub worker_id: String,
    pub incarnation: String,
    pub token: String,
    pub expires_at: DateTime<Utc>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LeaseCredentials {
    pub worker_id: String,
    pub incarnation: String,
    pub token: String,
}

/// Request for a placed workflow node, including its controller preflight binding.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NodeRequest {
    pub execution_key: String,
    pub placement: Placement,
    pub node_kind: NodeKind,
    pub plugin_id: Option<PluginId>,
    #[serde(default, with = "target_serde")]
    pub preflight_plugin_target: Option<AuthorizedPluginTarget>,
    pub version: Option<String>,
    pub integrity_digest: Option<String>,
    pub input: Value,
    pub exports: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", content = "request", rename_all = "camelCase")]
pub enum JobRequest {
    Typed(Box<NodeRequest>),
    Raw(Value),
}

impl JobRequest {
    /// Whether this request can be sent to the native Rust worker wire.
    /// Raw plugin execution remains subject to worker-side authorization.
    #[must_use]
    pub fn supports_native_wire(&self) -> bool {
        match self {
            Self::Typed(_) => true,
            Self::Raw(value) => serde_json::from_value::<NativeRawPlugin>(value.clone())
                .is_ok_and(|raw| raw.kind.as_deref().is_none_or(|kind| kind == "plugin")),
        }
    }
}

#[allow(dead_code)]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct NativeRawPlugin {
    kind: Option<String>,
    plugin_id: PluginId,
    workspace: String,
    operation_id: String,
    #[serde(default)]
    input: Value,
    #[serde(default, with = "target_serde")]
    preflight_plugin_target: Option<AuthorizedPluginTarget>,
    version: Option<String>,
    integrity_digest: Option<String>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum JobOutcome {
    Succeeded,
    Failed,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReturnedArtifact {
    pub path: String,
    #[serde(with = "artifact_bytes")]
    pub bytes: Vec<u8>,
    pub digest: String,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JobResult {
    pub outcome: JobOutcome,
    pub output: Value,
    pub artifacts: Vec<ReturnedArtifact>,
    pub error: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JobEvent {
    pub seq: u64,
    pub kind: String,
    pub payload: Value,
    pub timestamp: DateTime<Utc>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Job {
    pub id: String,
    pub status: JobStatus,
    pub request: JobRequest,
    pub lease: Option<Lease>,
    pub result: Option<JobResult>,
    pub stopped_at: Option<DateTime<Utc>>,
    pub events: Vec<JobEvent>,
    pub event_count: u64,
    pub archived: bool,
}

mod artifact_bytes {
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        let mut encoded = String::with_capacity(bytes.len().div_ceil(3) * 4);
        for chunk in bytes.chunks(3) {
            let a = chunk[0];
            let b = chunk.get(1).copied().unwrap_or(0);
            let c = chunk.get(2).copied().unwrap_or(0);
            encoded.push(ALPHABET[(a >> 2) as usize] as char);
            encoded.push(ALPHABET[(((a & 3) << 4) | (b >> 4)) as usize] as char);
            encoded.push(if chunk.len() > 1 {
                ALPHABET[(((b & 15) << 2) | (c >> 6)) as usize] as char
            } else {
                '='
            });
            encoded.push(if chunk.len() > 2 {
                ALPHABET[(c & 63) as usize] as char
            } else {
                '='
            });
        }
        serializer.serialize_str(&encoded)
    }

    fn value(byte: u8) -> Option<u8> {
        match byte {
            b'A'..=b'Z' => Some(byte - b'A'),
            b'a'..=b'z' => Some(byte - b'a' + 26),
            b'0'..=b'9' => Some(byte - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        #[derive(Deserialize)]
        #[serde(untagged)]
        enum WireBytes {
            Encoded(String),
            Legacy(Vec<u8>),
        }
        let text = match WireBytes::deserialize(deserializer)? {
            WireBytes::Encoded(text) => text,
            WireBytes::Legacy(bytes) => return Ok(bytes),
        };
        let input = text.as_bytes();
        if input.len() % 4 != 0 {
            return Err(D::Error::custom("invalid base64 length"));
        }
        let mut bytes = Vec::with_capacity(input.len() / 4 * 3);
        for (index, chunk) in input.as_chunks::<4>().0.iter().enumerate() {
            let last = index + 1 == input.len() / 4;
            let a = value(chunk[0]).ok_or_else(|| D::Error::custom("invalid base64 alphabet"))?;
            let b = value(chunk[1]).ok_or_else(|| D::Error::custom("invalid base64 alphabet"))?;
            bytes.push((a << 2) | (b >> 4));
            if chunk[2] == b'=' {
                if !last || chunk[3] != b'=' || b & 15 != 0 {
                    return Err(D::Error::custom("invalid base64 padding"));
                }
                continue;
            }
            let c = value(chunk[2]).ok_or_else(|| D::Error::custom("invalid base64 alphabet"))?;
            bytes.push((b << 4) | (c >> 2));
            if chunk[3] == b'=' {
                if !last || c & 3 != 0 {
                    return Err(D::Error::custom("invalid base64 padding"));
                }
                continue;
            }
            let d = value(chunk[3]).ok_or_else(|| D::Error::custom("invalid base64 alphabet"))?;
            bytes.push((c << 6) | d);
        }
        Ok(bytes)
    }
}

mod target_serde {
    use super::*;
    use serde::{Deserializer, Serializer};
    #[derive(Serialize, Deserialize)]
    #[serde(
        tag = "kind",
        rename_all = "camelCase",
        rename_all_fields = "camelCase",
        deny_unknown_fields
    )]
    enum WireTarget {
        BuiltIn {
            canonical_id: PluginId,
        },
        ManifestAction {
            package_id: String,
            action_name: String,
            version: String,
            integrity_digest: String,
        },
    }
    pub fn serialize<S: Serializer>(
        target: &Option<AuthorizedPluginTarget>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        let wire = target.as_ref().map(|target| match target {
            AuthorizedPluginTarget::BuiltIn { canonical_id } => WireTarget::BuiltIn {
                canonical_id: canonical_id.clone(),
            },
            AuthorizedPluginTarget::ManifestAction {
                package_id,
                action_name,
                version,
                integrity_digest,
            } => WireTarget::ManifestAction {
                package_id: package_id.clone(),
                action_name: action_name.clone(),
                version: version.clone(),
                integrity_digest: integrity_digest.clone(),
            },
        });
        wire.serialize(serializer)
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<AuthorizedPluginTarget>, D::Error> {
        Ok(
            Option::<WireTarget>::deserialize(deserializer)?.map(|target| match target {
                WireTarget::BuiltIn { canonical_id } => {
                    AuthorizedPluginTarget::BuiltIn { canonical_id }
                }
                WireTarget::ManifestAction {
                    package_id,
                    action_name,
                    version,
                    integrity_digest,
                } => AuthorizedPluginTarget::ManifestAction {
                    package_id,
                    action_name,
                    version,
                    integrity_digest,
                },
            }),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    struct Holder {
        #[serde(with = "target_serde")]
        target: Option<AuthorizedPluginTarget>,
    }
    #[test]
    fn artifact_bytes_use_canonical_base64() {
        for bytes in [
            vec![],
            vec![0],
            vec![0, 255],
            vec![0, 127, 255],
            (0..=255).collect(),
        ] {
            let artifact = ReturnedArtifact {
                path: "x".into(),
                bytes,
                digest: "digest".into(),
            };
            let encoded = serde_json::to_value(&artifact).unwrap();
            assert!(encoded["bytes"].is_string());
            assert_eq!(
                serde_json::from_value::<ReturnedArtifact>(encoded).unwrap(),
                artifact
            );
        }
        for encoded in [
            "A", "AAA", "A===", "AA=A", "AA==AAAA", "AB==", "AAB=", "AA-_", "AA==\n",
        ] {
            assert!(
                serde_json::from_value::<ReturnedArtifact>(
                    serde_json::json!({"path":"x", "bytes":encoded, "digest":"d"})
                )
                .is_err(),
                "{encoded:?}"
            );
        }
        let legacy: ReturnedArtifact = serde_json::from_value(
            serde_json::json!({"path":"x", "bytes":[0, 127, 255], "digest":"d"}),
        )
        .unwrap();
        assert_eq!(legacy.bytes, vec![0, 127, 255]);
        assert_eq!(serde_json::to_value(legacy).unwrap()["bytes"], "AH//");
        assert!(
            serde_json::from_value::<ReturnedArtifact>(
                serde_json::json!({"path":"x", "bytes":[256], "digest":"d"})
            )
            .is_err()
        );
    }
    #[test]
    fn targets_round_trip_and_validate_identifiers() {
        let targets = [
            None,
            Some(AuthorizedPluginTarget::BuiltIn {
                canonical_id: PluginId::new("noko/read").unwrap(),
            }),
            Some(AuthorizedPluginTarget::ManifestAction {
                package_id: "pkg".into(),
                action_name: "read".into(),
                version: "1".into(),
                integrity_digest: "sha256:abc".into(),
            }),
        ];
        for target in targets {
            let original = Holder { target };
            let encoded = serde_json::to_string(&original).unwrap();
            assert_eq!(serde_json::from_str::<Holder>(&encoded).unwrap(), original);
        }
        assert!(
            serde_json::from_str::<Holder>(
                r#"{"target":{"kind":"builtIn","canonicalId":"../bad"}}"#
            )
            .is_err()
        );
    }
}
