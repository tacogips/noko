use super::{ChildEnvironment, EnvMap, Vendor};
use serde_json::Value;
use std::{path::PathBuf, str::FromStr};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolPolicyPreset {
    NoTools,
    WebSearch,
    ShellReadonly,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Effort {
    None,
    Low,
    Medium,
    High,
    XHigh,
    Max,
}
impl Effort {
    pub const fn as_str(&self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
            Self::XHigh => "xhigh",
            Self::Max => "max",
        }
    }
}
impl FromStr for Effort {
    type Err = String;
    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value {
            "none" => Ok(Self::None),
            "low" => Ok(Self::Low),
            "medium" => Ok(Self::Medium),
            "high" => Ok(Self::High),
            "xhigh" => Ok(Self::XHigh),
            "max" => Ok(Self::Max),
            _ => Err(format!("unsupported effort: {value}")),
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionMode {
    None,
    Ask,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionPolicy {
    Cancel,
    Allow,
    Reject,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionOptionKind {
    AllowOnce,
    AllowAlways,
    RejectOnce,
    RejectAlways,
    Other(String),
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionOption {
    pub id: String,
    pub kind: PermissionOptionKind,
    pub name: String,
}
#[derive(Debug, Clone, PartialEq)]
pub struct PermissionPrompt {
    pub tool_call_id: String,
    pub title: String,
    pub kind: Option<String>,
    pub options: Vec<PermissionOption>,
    pub raw_input: Option<Value>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionDecision {
    Cancelled,
    Selected(String),
}
/// Select only an offered option whose kind matches the policy.
pub fn select_permission_option(
    policy: PermissionPolicy,
    offered: &[PermissionOption],
) -> PermissionDecision {
    offered
        .iter()
        .find(|option| {
            matches!(
                (policy, &option.kind),
                (
                    PermissionPolicy::Allow,
                    PermissionOptionKind::AllowOnce | PermissionOptionKind::AllowAlways
                ) | (
                    PermissionPolicy::Reject,
                    PermissionOptionKind::RejectOnce | PermissionOptionKind::RejectAlways
                )
            )
        })
        .map_or(PermissionDecision::Cancelled, |option| {
            PermissionDecision::Selected(option.id.clone())
        })
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanEntry {
    pub content: String,
    pub priority: String,
    pub status: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpServer {
    pub name: String,
    pub server_type: Option<String>,
    pub command: String,
    pub args: Vec<String>,
    pub env: ChildEnvironment,
}
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CursorApiOptions {
    pub repository_url: Option<String>,
    pub starting_ref: Option<String>,
    pub work_on_current_branch: Option<bool>,
    pub auto_create_pr: Option<bool>,
}
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum AuthCoordinationPolicy {
    #[default]
    SharedWriterUnverified,
    NokoExclusive,
    VerifiedVendorLock {
        lock_rel_path: String,
    },
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionConfig {
    pub vendor: Vendor,
    pub protocol_version: String,
    pub model: Option<String>,
    pub system_prompt: Option<String>,
    pub working_dir: Option<PathBuf>,
    pub executable: Option<String>,
    pub arguments: Vec<String>,
    pub env: EnvMap,
    pub extra_env: ChildEnvironment,
    pub base_url: Option<String>,
    pub provider_name: Option<String>,
    pub api_key_env: Option<String>,
    pub effort: Option<Effort>,
    pub web_search: bool,
    pub tool_policy_preset: Option<ToolPolicyPreset>,
    pub permissions: PermissionMode,
    pub mcp_servers: Vec<McpServer>,
    pub vendor_session_id: Option<String>,
    /// A later step of the run continues this conversation, so the vendor must
    /// persist it. Codex starts an ephemeral thread when a tool policy preset
    /// applies and neither this nor a resume id is set.
    pub session_reuse: bool,
    pub retry: RetryPolicy,
    pub cursor_api: Option<CursorApiOptions>,
    pub codex_auth_coordination: AuthCoordinationPolicy,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImageInput {
    pub mime_type: String,
    pub data_base64: Option<String>,
    pub local_path: Option<PathBuf>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct TurnInput {
    pub prompt: String,
    pub images: Vec<ImageInput>,
    pub output_schema: Option<Value>,
    pub model_override: Option<String>,
    pub effort_override: Option<Effort>,
}
/// Token accounting normalized across vendors. `input_tokens` includes
/// `cached_input_tokens`, and `output_tokens` includes `reasoning_output_tokens`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Usage {
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub cached_input_tokens: Option<u64>,
    /// The vendor's own total. Never derived here: consumers add input and
    /// output only when it is absent.
    pub total_tokens: Option<u64>,
    pub reasoning_output_tokens: Option<u64>,
    pub context_used: Option<u64>,
    pub context_window: Option<u64>,
    pub cost_usd: Option<f64>,
}
#[derive(Debug, Clone, PartialEq)]
pub struct TurnResult {
    pub result_text: String,
    pub vendor_session_id: Option<String>,
    pub usage: Option<Usage>,
    pub stop_reason: String,
}
#[derive(Debug, Clone, PartialEq)]
pub enum AgentEvent {
    PermissionDenied {
        tool_name: String,
        request_id: Value,
    },
    TextDelta(String),
    ThinkingDelta(String),
    ResponseSnapshot(String),
    ToolCall {
        id: String,
        title: String,
        kind: Option<String>,
        status: Option<String>,
        location: Option<String>,
        input: Option<Value>,
        output: Option<Value>,
    },
    Plan(Vec<PlanEntry>),
    Usage(Usage),
    Warning(String),
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryPolicy {
    pub max_attempts: u32,
    pub initial_delay_ms: u64,
    pub max_delay_ms: u64,
}
impl RetryPolicy {
    pub fn clamped(self) -> Self {
        let initial_delay_ms = self.initial_delay_ms.min(60_000);
        Self {
            max_attempts: self.max_attempts.clamp(1, 10),
            initial_delay_ms,
            max_delay_ms: self.max_delay_ms.min(60_000).max(initial_delay_ms),
        }
    }
}
