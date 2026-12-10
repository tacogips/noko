//! JSON-RPC envelopes and the typed mesh/v2 method catalog.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::str::FromStr;

use crate::framing::{ArtifactHeader, StreamClass};

/// Error codes assigned by the mesh/v2 protocol.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(i64)]
pub enum ErrorCode {
    ParseError = -32700,
    InvalidRequest = -32600,
    MethodNotFound = -32601,
    InvalidParams = -32602,
    InternalError = -32603,
    AuthRequired = -32000,
    StaleSession = -32010,
    StaleEpoch = -32011,
    ConflictingBotAtEpoch = -32012,
    WrongStreamClass = -32013,
    FrameTooLarge = -32014,
    RoleForbidden = -32015,
    HopLimitExceeded = -32016,
    PreReady = -32017,
    UnsupportedVersion = -32022,
}
impl ErrorCode {
    pub const fn as_i64(self) -> i64 {
        self as i64
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub jsonrpc: String,
    pub id: u64,
    pub method: String,
    pub params: Value,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Notification {
    pub jsonrpc: String,
    pub method: String,
    pub params: Value,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ResponseBody {
    Result { result: Value },
    Error { error: RpcError },
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Response {
    pub jsonrpc: String,
    pub id: u64,
    #[serde(flatten)]
    pub body: ResponseBody,
}
#[derive(Debug, Clone, PartialEq)]
pub enum Message {
    Request(Request),
    Notification(Notification),
    Response(Response),
}

/// Parses the mesh/v2 JSON-RPC subset. Requests and notifications require params,
/// response ids must be unsigned integers, and batches are unsupported. Parse
/// errors close the stream rather than producing an id-null response.
pub fn parse_message(bytes: &[u8]) -> Result<Message, ErrorCode> {
    let value: Value = serde_json::from_slice(bytes).map_err(|_| ErrorCode::ParseError)?;
    let object = value.as_object().ok_or(ErrorCode::InvalidRequest)?;
    if object.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
        return Err(ErrorCode::InvalidRequest);
    }
    if let Some(id) = object.get("id")
        && !id.is_u64()
    {
        return Err(ErrorCode::InvalidRequest);
    }
    if object.contains_key("method") {
        if object.contains_key("id") {
            serde_json::from_value(value)
                .map(Message::Request)
                .map_err(|_| ErrorCode::InvalidRequest)
        } else {
            serde_json::from_value(value)
                .map(Message::Notification)
                .map_err(|_| ErrorCode::InvalidRequest)
        }
    } else {
        // Check explicitly: flatten with an untagged enum otherwise ignores extra keys.
        if object.len() != 3 || object.contains_key("result") == object.contains_key("error") {
            return Err(ErrorCode::InvalidRequest);
        }
        serde_json::from_value(value)
            .map(Message::Response)
            .map_err(|_| ErrorCode::InvalidRequest)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NodeRole {
    Main,
    Sub,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WireMethod {
    #[serde(rename = "agent/hello")]
    AgentHello,
    #[serde(rename = "agent/heartbeat")]
    AgentHeartbeat,
    #[serde(rename = "agent/goodbye")]
    AgentGoodbye,
    #[serde(rename = "node/telemetry")]
    NodeTelemetry,
    #[serde(rename = "node/workflows.list")]
    NodeWorkflowsList,
    #[serde(rename = "workflow/bundle.push")]
    WorkflowBundlePush,
    #[serde(rename = "drone/delegate")]
    DroneDelegate,
    #[serde(rename = "drone/query_attempt")]
    DroneQueryAttempt,
    #[serde(rename = "drone/cancel")]
    DroneCancel,
    #[serde(rename = "drone/progress")]
    DroneProgress,
    #[serde(rename = "drone/escalate")]
    DroneEscalate,
    #[serde(rename = "drone/answer")]
    DroneAnswer,
    #[serde(rename = "drone/result")]
    DroneResult,
}
impl WireMethod {
    pub const ALL: [Self; 13] = [
        Self::AgentHello,
        Self::AgentHeartbeat,
        Self::AgentGoodbye,
        Self::NodeTelemetry,
        Self::NodeWorkflowsList,
        Self::WorkflowBundlePush,
        Self::DroneDelegate,
        Self::DroneQueryAttempt,
        Self::DroneCancel,
        Self::DroneProgress,
        Self::DroneEscalate,
        Self::DroneAnswer,
        Self::DroneResult,
    ];
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::AgentHello => "agent/hello",
            Self::AgentHeartbeat => "agent/heartbeat",
            Self::AgentGoodbye => "agent/goodbye",
            Self::NodeTelemetry => "node/telemetry",
            Self::NodeWorkflowsList => "node/workflows.list",
            Self::WorkflowBundlePush => "workflow/bundle.push",
            Self::DroneDelegate => "drone/delegate",
            Self::DroneQueryAttempt => "drone/query_attempt",
            Self::DroneCancel => "drone/cancel",
            Self::DroneProgress => "drone/progress",
            Self::DroneEscalate => "drone/escalate",
            Self::DroneAnswer => "drone/answer",
            Self::DroneResult => "drone/result",
        }
    }
}

/// Identifies an attempt for authenticated reconciliation.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QueryAttemptParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub epoch: u64,
}

/// The durable admission decision for a queried attempt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueryAttemptResult {
    Accepted,
    Rejected,
}
impl FromStr for WireMethod {
    type Err = ErrorCode;
    fn from_str(value: &str) -> Result<Self, Self::Err> {
        Self::ALL
            .into_iter()
            .find(|method| method.as_str() == value)
            .ok_or(ErrorCode::MethodNotFound)
    }
}
pub const fn method_stream_class(method: WireMethod) -> StreamClass {
    match method {
        WireMethod::WorkflowBundlePush
        | WireMethod::DroneDelegate
        | WireMethod::DroneProgress
        | WireMethod::DroneResult => StreamClass::Task,
        _ => StreamClass::Control,
    }
}
pub const fn grants_execution_authority(method: WireMethod) -> bool {
    matches!(
        method,
        WireMethod::WorkflowBundlePush
            | WireMethod::DroneDelegate
            | WireMethod::DroneCancel
            | WireMethod::DroneAnswer
    )
}
pub fn role_allowed_v2(sender: NodeRole, receiver: NodeRole, method: WireMethod) -> bool {
    match method {
        WireMethod::AgentHello
        | WireMethod::AgentHeartbeat
        | WireMethod::AgentGoodbye
        | WireMethod::NodeTelemetry => true,
        WireMethod::DroneProgress | WireMethod::DroneEscalate | WireMethod::DroneResult => {
            sender == NodeRole::Sub && receiver == NodeRole::Main
        }
        _ => sender == NodeRole::Main && receiver == NodeRole::Sub,
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HelloParams {
    pub protocol_versions: Vec<u64>,
    pub env_id: String,
    pub bot_id: String,
    pub epoch: u64,
    pub role: NodeRole,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HelloResult {
    pub version: u64,
    pub env_id: String,
    pub bot_id: String,
    pub epoch: u64,
    pub role: NodeRole,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HeartbeatParams {
    pub seq: u64,
    pub timestamp_ms: u64,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HeartbeatResult {
    pub seq: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoodbyeParams {
    pub reason: String,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AiQuotaHeadroom {
    pub vendor: String,
    pub remaining_ratio: f64,
    pub rate_limited: bool,
    pub resets_at: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActiveTask {
    pub task_id: String,
    pub attempt_id: u64,
    pub state: String,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NodeTelemetry {
    pub node_id: String,
    pub role: NodeRole,
    pub cpu_utilization: f64,
    pub memory_free_mib: u64,
    pub disk_free_mib: u64,
    pub active_drones: u64,
    pub max_drones: u64,
    pub delegatable_tags: Vec<String>,
    pub capability_tags: Vec<String>,
    pub toolchains: Vec<String>,
    pub ai_quotas: Vec<AiQuotaHeadroom>,
    pub workflow_catalog_digest: String,
    pub active_tasks: Vec<ActiveTask>,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WorkflowsListParams {
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WorkflowsListResult {
    pub workflows: Vec<String>,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BundlePushParams {
    pub topic_id: String,
    pub task_id: String,
    pub attempt_id: u64,
    pub workflow_id: String,
    #[serde(deserialize_with = "crate::framing::deserialize_digest")]
    pub content_sha256: String,
    pub byte_len: u64,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BundlePushResult {
    Staged,
    AlreadyCached,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PluginTier {
    Read,
    Write,
    Admin,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TopicSandboxCeiling {
    pub allowed_executables: Option<Vec<String>>,
    pub denied_executables: Vec<String>,
    pub max_tier: Option<PluginTier>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkspaceMode {
    GitBundleDelta,
    PreSyncedCheckout,
    None,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WorkspaceSpec {
    pub mode: WorkspaceMode,
    pub base_commit: Option<String>,
    pub has_patch: bool,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DelegateParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub hop_count: u64,
    pub topic_id: String,
    #[serde(deserialize_with = "crate::framing::deserialize_digest")]
    pub workflow_sha256: String,
    pub params: Value,
    pub required_tags: Vec<String>,
    pub required_capabilities: Vec<String>,
    pub required_vendors: Vec<String>,
    pub policy: TopicSandboxCeiling,
    pub workspace: WorkspaceSpec,
    pub wait_user_timeout_s: u64,
    pub deadline_ms: u64,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RejectReason {
    Overloaded,
    QuotaExhausted,
    MissingToolchain,
    MissingCapability,
    PolicyBlocked,
    HopLimitExceeded,
    UnauthorizedRole,
    BundleNotStaged,
    MissingBaseCommit,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DelegateAck {
    Accepted,
    DuplicateInFlight,
    ReplayTerminal { status: String },
    Rejected(RejectReason),
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CancelParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CancelResult {
    CancelAck { stopped_at_ms: u64 },
    CancelPending,
    AlreadyTerminal,
    UnknownTask,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProgressNotification {
    pub task_id: String,
    pub attempt_id: u64,
    pub seq: u64,
    pub status: String,
    pub payload: Value,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EscalateParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub request_id: String,
    pub kind: Value,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EscalateResult {
    Received,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AnswerParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub request_id: String,
    pub answer: Value,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AnswerResult {
    Resolved,
    AlreadyResolved,
    Conflict,
    NotPending,
    StaleAttempt,
    UnknownTask,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DelegatedReceipt {
    pub status: String,
    pub exit_code: Option<i32>,
    pub steps_completed: u64,
    pub artifact_count: u64,
}
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResultParams {
    pub task_id: String,
    pub attempt_id: u64,
    pub receipt: DelegatedReceipt,
    pub output: ArtifactHeader,
    pub patch: Option<ArtifactHeader>,
    pub epoch: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResultAck {
    Committed,
    Duplicate,
}
