use std::{
    collections::{BTreeMap, BTreeSet},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize, Serializer, ser::Error as _};
use serde_json::{Map, Value};
use zeroize::Zeroize;

use super::{MAX_WORKER_RECORD_BYTES, WorkerError};

pub const WORKER_REQUEST_VERSION: u32 = 4;
pub const WORKER_RECORD_VERSION: u32 = 2;
pub(super) const MAX_REJECTION_BYTES: usize = 4096;
pub(super) const PRIVATE_REJECTION: &str = "ephemeral agent output contract rejected";
const APPLE_EPOCH: Duration = Duration::from_secs(978_307_200);

/// Serialize an embedded JSON value with sorted keys, so frames do not depend
/// on `serde_json/preserve_order`. Typed fields keep their declaration order.
fn sorted<T: Serialize, S: Serializer>(value: &T, serializer: S) -> Result<S::Ok, S::Error> {
    let mut value = serde_json::to_value(value).map_err(S::Error::custom)?;
    value.sort_all_objects();
    value.serialize(serializer)
}

/// Capabilities negotiated explicitly in a version 4 request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum WorkerCapability {
    EphemeralHome,
    NativeStructuredOutput,
    ValidationRejection,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerRequest {
    pub version: u32,
    pub capabilities: Vec<WorkerCapability>,
    pub input: WorkerInput,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deadline: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous_vendor_session_id: Option<String>,
    pub supervisor_mode: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ephemeral_home: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub credentials: Option<Vec<WorkerCredential>>,
}

impl WorkerRequest {
    #[must_use]
    pub fn is_ephemeral(&self) -> bool {
        self.ephemeral_home == Some(true)
    }

    pub fn deadline_time(&self) -> Result<Option<SystemTime>, WorkerError> {
        self.deadline
            .map(|deadline| {
                // Keep conversions within the common Foundation/chrono range.
                if !deadline.is_finite() || deadline.abs() > 1_000_000_000_000.0 {
                    return Err(WorkerError::InvalidRequest);
                }
                let epoch = UNIX_EPOCH
                    .checked_add(APPLE_EPOCH)
                    .ok_or(WorkerError::InvalidRequest)?;
                let distance = Duration::try_from_secs_f64(deadline.abs())
                    .map_err(|_| WorkerError::InvalidRequest)?;
                if deadline.is_sign_negative() {
                    epoch.checked_sub(distance)
                } else {
                    epoch.checked_add(distance)
                }
                .ok_or(WorkerError::InvalidRequest)
            })
            .transpose()
    }

    pub(super) fn validate(&self) -> Result<(), WorkerError> {
        if self.version != WORKER_REQUEST_VERSION {
            return Err(WorkerError::UnsupportedRequestVersion);
        }
        let mut expected = BTreeSet::from([WorkerCapability::ValidationRejection]);
        if self.is_ephemeral() {
            expected.insert(WorkerCapability::EphemeralHome);
        }
        if self
            .input
            .node
            .output
            .as_ref()
            .is_some_and(|output| output.native_structured_output == Some(true))
        {
            expected.insert(WorkerCapability::NativeStructuredOutput);
        }
        if self.capabilities.len() != expected.len()
            || self.capabilities.iter().copied().collect::<BTreeSet<_>>() != expected
            || self.input.node.sandbox.is_some()
            || self.input.execution_index == 0
            || ["id", "model", "sandbox", "output", "sessionPolicy"]
                .iter()
                .any(|field| self.input.node.backend_fields.contains_key(*field))
            || self.input.node.output.as_ref().is_some_and(|output| {
                ["jsonSchema", "nativeStructuredOutput"]
                    .iter()
                    .any(|field| output.fields.contains_key(*field))
            })
        {
            return Err(WorkerError::InvalidRequest);
        }
        self.deadline_time()?;
        if self.is_ephemeral() {
            let schema = self
                .input
                .node
                .output
                .as_ref()
                .and_then(|output| output.json_schema.as_ref())
                .ok_or(WorkerError::GuestRefused)?;
            noko_workflow::validate::validate_output_schema(schema)
                .map_err(|_| WorkerError::GuestRefused)?;
            if self.previous_vendor_session_id.is_some()
                || self
                    .input
                    .agent_environment
                    .keys()
                    .chain(
                        self.input
                            .mcp_servers
                            .iter()
                            .flat_map(|server| server.environment.keys()),
                    )
                    .any(|key| {
                        matches!(key.as_str(), "HOME" | "TMPDIR" | "TMP" | "TEMP")
                            || key.starts_with("LD_")
                            || key.starts_with("DYLD_")
                    })
                || [&self.input.session_policy, &self.input.node.session_policy]
                    .into_iter()
                    .any(|session| {
                        session
                            .as_ref()
                            .is_some_and(|policy| policy.mode == Some(WorkerSessionMode::Reuse))
                    })
            {
                return Err(WorkerError::GuestRefused);
            }
        } else if self
            .credentials
            .as_ref()
            .is_some_and(|credentials| !credentials.is_empty())
        {
            return Err(WorkerError::GuestRefused);
        }
        Ok(())
    }
}

/// The protocol-level adapter input. Backend-specific node fields stay
/// round-trippable and are interpreted by the selected adapter.
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerInput {
    pub node: WorkerNode,
    pub prompt_text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fresh_prompt_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resumed_prompt_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_prompt_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_policy: Option<WorkerSessionPolicy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub execution_identity: Option<WorkerExecutionIdentity>,
    #[serde(serialize_with = "sorted")]
    pub arguments: Map<String, Value>,
    #[serde(serialize_with = "sorted")]
    pub merged_variables: Map<String, Value>,
    pub agent_environment: BTreeMap<String, String>,
    pub execution_index: u64,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "sorted")]
    pub output: Option<Map<String, Value>>,
    #[serde(default)]
    pub mcp_servers: Vec<WorkerMcpServer>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkerNode {
    pub id: String,
    pub model: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sandbox: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<WorkerOutputContract>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_policy: Option<WorkerSessionPolicy>,
    #[serde(flatten, serialize_with = "sorted")]
    pub backend_fields: Map<String, Value>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkerOutputContract {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native_structured_output: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "sorted")]
    pub json_schema: Option<Value>,
    #[serde(flatten, serialize_with = "sorted")]
    pub fields: Map<String, Value>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerExecutionIdentity {
    pub workflow_run_id: String,
    pub workflow_session_id: String,
    pub step_id: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerSessionPolicy {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<WorkerSessionMode>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inherit_from_step_id: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WorkerSessionMode {
    New,
    Reuse,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerMcpServer {
    pub name: String,
    pub command: String,
    pub arguments: Vec<String>,
    pub environment: BTreeMap<String, String>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerCredential {
    pub home_path: String,
    pub value: String,
}

impl Drop for WorkerCredential {
    fn drop(&mut self) {
        self.value.zeroize();
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerEvent {
    pub provider: String,
    pub event_type: String,
    pub is_delta: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_delta: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_snapshot: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "sorted")]
    pub usage: Option<Map<String, Value>>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "sorted")]
    pub metadata: Option<Map<String, Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sequence: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub at: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub backend_session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "sorted")]
    pub activity: Option<Map<String, Value>>,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerOutput {
    pub provider: String,
    pub model: String,
    pub prompt_text: String,
    pub completion_passed: bool,
    #[serde(default = "always")]
    pub when: BTreeMap<String, bool>,
    #[serde(serialize_with = "sorted")]
    pub payload: Map<String, Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<WorkerUsage>,
}

fn always() -> BTreeMap<String, bool> {
    BTreeMap::from([("always".into(), true)])
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerUsage {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_read_input_tokens: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_creation_input_tokens: Option<u64>,
    #[serde(serialize_with = "sorted")]
    pub provider_raw: Map<String, Value>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkerFailureCode {
    ProviderError,
    InvalidInput,
    PolicyBlocked,
    Timeout,
    Cancelled,
    InvalidOutput,
    TemplateResolutionFailed,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WorkerFailure {
    pub code: WorkerFailureCode,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_retryable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub retry_after_seconds: Option<f64>,
}

impl WorkerFailure {
    pub(super) fn fixed(code: WorkerFailureCode, message: &str) -> Self {
        Self {
            code,
            message: message.into(),
            is_retryable: None,
            retry_after_seconds: None,
        }
    }
}

#[derive(Serialize)]
#[serde(
    tag = "kind",
    rename_all = "lowercase",
    rename_all_fields = "camelCase"
)]
// gpui enables serde_json/preserve_order under workspace feature unification,
// which enlarges `Value`; the variant sizes are not a hot-path concern.
#[allow(clippy::large_enum_variant)]
pub enum WorkerRecord {
    Event {
        event: Box<WorkerEvent>,
    },
    Result {
        output: WorkerOutput,
        #[serde(skip_serializing_if = "Option::is_none")]
        vendor_session_id: Option<String>,
    },
    Failure {
        failure: WorkerFailure,
        #[serde(skip_serializing_if = "Option::is_none")]
        vendor_session_id: Option<String>,
    },
    Rejected {
        rejection: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        vendor_session_id: Option<String>,
    },
}

impl WorkerRecord {
    pub(super) fn validate(&self, private: bool) -> Result<(), WorkerError> {
        let session = match self {
            Self::Event { .. } if private => return Err(WorkerError::InvalidRecord),
            Self::Event { .. } => None,
            Self::Result {
                output,
                vendor_session_id,
            } => {
                if private
                    && (!output.completion_passed
                        || !output.prompt_text.is_empty()
                        || !private_routing(&output.when)
                        || !private_metadata(&output.provider)
                        || !private_metadata(&output.model)
                        || output
                            .usage
                            .as_ref()
                            .is_some_and(|usage| !usage.provider_raw.is_empty()))
                {
                    return Err(WorkerError::InvalidRecord);
                }
                vendor_session_id.as_ref()
            }
            Self::Failure {
                failure,
                vendor_session_id,
            } => {
                if failure.retry_after_seconds.is_some_and(|value| {
                    !value.is_finite() || !(0.0..i64::MAX as f64).contains(&value)
                }) || (private && failure.message != "ephemeral agent execution failed")
                {
                    return Err(WorkerError::InvalidRecord);
                }
                vendor_session_id.as_ref()
            }
            Self::Rejected {
                rejection,
                vendor_session_id,
            } => {
                if rejection.is_empty()
                    || rejection.len() > MAX_REJECTION_BYTES
                    || (private && rejection != PRIVATE_REJECTION)
                {
                    return Err(WorkerError::InvalidRecord);
                }
                vendor_session_id.as_ref()
            }
        };
        if private && session.is_some() {
            return Err(WorkerError::InvalidRecord);
        }
        Ok(())
    }

    pub(super) fn is_event(&self) -> bool {
        matches!(self, Self::Event { .. })
    }
}

pub(super) fn private_metadata(value: &str) -> bool {
    value.len() <= 128
        && value
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"_.:/@+-".contains(&byte))
}

pub(super) fn private_routing(when: &BTreeMap<String, bool>) -> bool {
    when.len() <= 32
        && when.keys().all(|key| {
            (1..=64).contains(&key.len())
                && key
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
        })
}

#[derive(Serialize)]
pub(super) struct RecordFrame<'a> {
    pub version: u32,
    #[serde(flatten)]
    pub record: &'a WorkerRecord,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RawRecord {
    version: u32,
    kind: RecordKind,
    event: Option<Box<WorkerEvent>>,
    output: Option<WorkerOutput>,
    failure: Option<WorkerFailure>,
    rejection: Option<String>,
    vendor_session_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum RecordKind {
    Event,
    Result,
    Failure,
    Rejected,
}

pub(super) fn decode_record(bytes: &[u8], private: bool) -> Result<WorkerRecord, WorkerError> {
    if bytes.len() > MAX_WORKER_RECORD_BYTES {
        return Err(WorkerError::RecordTooLarge);
    }
    if bytes.contains(&b'\n') {
        return Err(WorkerError::InvalidRecord);
    }
    let raw: RawRecord = serde_json::from_slice(bytes).map_err(|_| WorkerError::InvalidRecord)?;
    if raw.version != WORKER_RECORD_VERSION {
        return Err(WorkerError::UnsupportedRecordVersion);
    }
    let RawRecord {
        kind,
        event,
        output,
        failure,
        rejection,
        vendor_session_id,
        ..
    } = raw;
    let record = match (kind, event, output, failure, rejection) {
        (RecordKind::Event, Some(event), None, None, None) if vendor_session_id.is_none() => {
            WorkerRecord::Event { event }
        }
        (RecordKind::Result, None, Some(output), None, None) => WorkerRecord::Result {
            output,
            vendor_session_id,
        },
        (RecordKind::Failure, None, None, Some(failure), None) => WorkerRecord::Failure {
            failure,
            vendor_session_id,
        },
        (RecordKind::Rejected, None, None, None, Some(rejection)) => WorkerRecord::Rejected {
            rejection,
            vendor_session_id,
        },
        _ => return Err(WorkerError::InvalidRecord),
    };
    record.validate(private)?;
    Ok(record)
}
